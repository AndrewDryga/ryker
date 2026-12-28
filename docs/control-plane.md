# Ryker control plane

A local web dashboard for the operator who runs Ryker, and for whoever has
to work out why it did something.

This document is the console's capability inventory and the reasons behind its
design. The redesign plan it once pointed at was retired on 2026-09-25;
[history.md](history.md) records where each part landed.

Every page reads durable state; nothing is shown that Ryker does not keep.
Usage, for example, reads one execution ledger in which admission, Work and
learning executions each keep the effective Coop target, provider usage when
present, and remote timing boundaries. Missing provider telemetry stays
explicitly unmeasured rather than appearing as zero.

## Route map

Execution reading uses two named surfaces, and their routes match those names.
There are no compatibility aliases for earlier paths.

Every console path comes from `Ryker.ControlPlane.Paths`, and a page path is a
`~p` path checked against the route map when it compiles. A record is addressed
by its plain id or slug, never by the reference Ryker keeps for it: the route
already names the kind, so `/incident-rooms/demo-checkout-readiness`, not
`/incident-rooms/incident-room%3Ademo-checkout-readiness`, and
`/actions/memory/<id>/forget`, not `/actions/memory/memory%3A<id>/forget`. A
reference of another shape keeps its own prefix, readably
(`/failures/delivery/platform-action:<id>`), and query values keep `:`, `@` and
`/` as written. An address that repeats its kind's prefix answers 404.

| Surface | Route | What it holds |
| --- | --- | --- |
| **Activity** | `/` and `/activity` | The global list of inputs, running work and delivered answers, with its filters in the query string. It leads with how many requests it lists, then how many are in progress and how many need you, each counted from the rows its view lists and opening that view. One toolbar row holds search, the work included, the All · Needs you · In progress · Finished views, then a chip per filter and "+ Filter", which picks a field, then a value, which applies at once. Search matches message text, the repository the request's work used and a scheduled run's schedule, and applies as you type, as every list's search does. Each request is one row that opens its timeline; a message that started no work says what routing did with it (Answered right away, Reaction selected, No response needed), Routing while a routing worker holds it, and Queued only while it waits to be picked up. A worker problem and the scheduled runs coming up follow the list as sections. `/` is the application root and renders the same list. |
| **Timeline** | `/timeline/:id` | One request's chronological case file, titled by its subject. It includes each model request's retained briefing, response checks and technical identity in place. `:id` is the request's id. A request a message started has the message's id, so a message with no request of its own opens that message's page at the address its request takes once routing starts one. |

### Live updates

An open page redraws when something it shows changes, and only then. Each
context announces its own changes once they commit (`Ryker.PubSub`,
`Ryker.Repo.after_commit/1`) on topics it owns and documents beside its
`subscribe_*` functions: a message on `Ryker.Ingress.Inbox`'s, a request and
anything any context keeps for it on `Ryker.Episodes`', a Slack channel on
`Ryker.Slack.ChannelConfigurations`', the settings on `Ryker.Settings`', and so
on. An announcement carries the ids of what changed and never a body; a page
reads the change back through its projection. A broadcast inside a
transaction waits for the outermost commit and is dropped if it rolls back,
and the same announcement made twice in one transaction is sent once.

Each page declares the topics it listens to beside what it shows, in its page
or projection module (`ActivityPage.subscriptions/0`,
`EpisodeProjection.subscriptions/1`, `SettingsView.subscriptions/0`, ...);
`Pages.subscriptions/2` dispatches the secondary pages. Detail pages listen to
their own record (one request, one conversation, one channel, one room, one
schedule), lists to their feed. The live shell subscribes when the socket
connects and before every read of a page, drops the topics of the page it
left, adds what every page can show (Slack names, retention passes, and the
setup steps while setup is unfinished), and turns a burst of announcements
into one reload a tenth of a second later. A page that could not be read is
tried again with backoff until it can.

Nothing re-reads a page on a timer. Two things change with time alone and keep
a clock of their own: Chat's "Routing 12s" counter ticks in the browser
(`elapsed-time.mjs`), and `ControlPlane.WorkerLiveness`, which runs beside the
console, asks the fleet every ten seconds which Coop workers stopped
reporting, because a worker that stops polling writes nothing. Relative times
such as "2 min ago" are read when the page last redrew.

Until 2026-09-26 a PostgreSQL trigger on 93 tables sent each table's name to
one listener, which mapped it to the pages it might reach, and every open page
also re-read everything every five seconds. A migration dropped the triggers;
rolling it back restores them.

A detail page whose record does not exist (a timeline, schedule, incident room,
conversation, failure or channel) answers 404 on its first, server-rendered
load, with the same page a browser shows for it; live navigation inside the
page makes no HTTP request and so has no status. `/settings` is the Settings
overview, the way `/integrations` is the Integrations overview: each of the two
sidebar groups opens on its overview, which lists its pages with what each sets
or where it stands.

### Timeline evidence: what is recorded and what is not

The Timeline groups evidence by the durable owner each step was recorded
against (the input row, the Work turn, or the remote turn id on an activity
event), never by the nearest message in time. Which inputs a turn was built
from is recorded beside its frozen submission (`episode_work_turns.selected_input_refs`);
a turn frozen before that column, or stopped before it chose its messages,
names no inputs in its heading and is never reconstructed from today's episode
state. A record a turn saved stays with that turn.

A person reads the engine's objects in their own words: a Work turn is a
**run** ("Run 3 · Continues Run 2", "Run 2 finished"), the episode is the
**request**, and each kernel transition is a plain sentence that says what
happened to the request ("Message added", "Handed to a new run", "Waiting for
an answer", "Picked up again after waiting", "Answer accepted", "Request
stopped"). `Ryker.Episodes.Words.lifecycle_title/1` is the one vocabulary, shared
with the Slack work record; the kernel's names stay in the code and the logs,
and no heading, badge or label on the page says turn, owner, episode or lease.

Getting ready shows, per input, one **Participation** card, then the input's
queue. The card holds the participation settings, the standing rules and the
engagement decision. Settings and decision read
`ingress_inbox_entries.engagement_receipt`, written by the adapter that admitted
the input: the entry path, the effective proactive/shadow values with the
source each one won from, and the outcome of every predicate the gate actually
reached. The Slack gate short-circuits, and the receipt records that honestly;
a predicate it never ran renders "Not checked", never "No". Explicit Chat and
shortcut submissions record that they bypassed channel settings instead of
inventing Slack checks. Inputs without a receipt render "not recorded"; nothing
is recomputed from today's settings.

The card's standing rules read
`standing_rule_inventories`, written once per accepted input after custody
commits and outside that transaction: every standing rule in the workspace at
that moment with the verdict it got (matched, not matched, other channel,
paused, expired, or not considered when it sat outside the runtime's 100-rule
candidate window). The recorder is observation only; it does not change which
rules schedule work, and a failure to write it never fails the input. A
recorded empty inventory renders "No standing rules existed"; an absent row
renders "Standing-rule evaluation was not recorded", and the two are never
conflated with "0 matched". The inventory expires with episode history.

Getting ready ends with an **Input queue** card per input: saved or not,
waiting for what, and whether routing picked it up. It reads only the durable
custody row (`ingress_inbox_entries` status, claim count, retry time, latest
error) and the earliest admission attempt, whose insertion is the routing claim.
A decided input is "Handed to routing" with its recorded claim time and queue
wait; an input with no surviving attempt row says "Not recorded" for both,
never a zero-second wait. Pending inputs read the live queue and label that
state current: a held lease is "Handed to routing", a future retry time is
"Waiting to retry" with the eligible-after time (eligible, not promised), and
an earlier pending input in the same transport, conversation and execution
mode is named and linked as the blocker. Blocked inputs say automatic retries
stopped and link the existing recovery page; superseded inputs keep their save
facts and say a newer revision won. No source acknowledgement log exists, so
that row is always "Not recorded".

A message with no request of its own (a greeting routing answered itself, one
it reacted to or left alone, or one still waiting for routing) opens a message
page at `/timeline/<id>`, the message's own id, drawn with the request page's parts: the
header says what the message says, its Slack mentions named from the names
cache, what happened to it in Activity's words, when, and where it was sent; the
summary strip carries its response time (to the first thing Ryker sent) and
routing cost when they are known and leaves out what a single message never has;
and one Message band reads in the request page's order, with the request page's
cards: Intake is the message as it was sent and its Participation card; Routing
is the Queue, Search for related history and Routing briefing cards, then routing's
decision; Answer is what Ryker sent (each message and each reaction in the order
they went out, or that it stayed quiet and why). Learning that read the message
follows as its own chapter. For a message in a Slack thread with other
messages, the header links to all of them ("All messages in this thread →",
Activity narrowed to the thread), as a request's header does. A Slack message's
page and a Chat message's page differ only in the facts of where it was sent.

A Work briefing shows its messages as routing's does. **New messages** are the
ones the run was started for. **Earlier in this request** holds the request's
earlier messages: a run that starts a new session is sent them again, and the
row says how many the limits left out and which limit cut them (beyond the most
recent messages the history window keeps, or to fit the size limit). A run that
continues the same session sends only what is new, so the row lists what its
earlier runs sent as already in saved conversation context. Those messages are
read from the earlier runs' own frozen submissions, following each run's
`parent_submission_ref` through runs of the same session and request, and are
never counted as sent or as missing; where retention removed an earlier run,
the row says only some are still kept. A kind of saved context the selection
cut says beside its row how many of how many were sent ("1 of 3 source notes").
Sent is counted from the frozen context, which is the exact set that reached
the model, so a stale or wrong ledger can never inflate it. How many there
were, and the two kinds of omission, come from
`episode_work_turns.selection_ledger`, written beside the frozen submission
while the selection was being made and kept, with its limits, as the Selection
record under the briefing's Details. A run frozen before that column has no
Details. Routing rows read the frozen admission snapshot:
"N checked · M offered" from its conversation episode count and candidate list,
with recorded knowledge omissions; without a retained snapshot the row says the
search scope was not recorded. Offered is not chosen — the model's choice is a
later fact on its own card.

The work phase opens with a **Work setup** card per Work run (and one on the
pinned session while no run has claimed it), before the Work briefing. Its rows
say, in order: **Request**, whether the message that started the run began the
request or was added to it, from routing's recorded decision for that message
(naming the earlier request routing linked as background, if any);
**Environment**, the environment the session recorded and why the work ran
there, read from where the request came from the way the runtime chose it (a
Slack channel's own, the default for a direct message, the incident room's, a
Chat conversation's, the one holding a GitHub event's repository, a webhook
source's), or "None" for work outside any environment; **Repository** or
**Repositories**, each with "can change it" or "read only" from the workspace
Coop reported when the briefing was frozen; **Emisar**, the account the session
pinned, when there is one; and **Session**, new, continued, or new replacing an
earlier session (because a message was edited, or with the reason not
recorded). Display names come from today's settings; everything else is the
run's own record. A ready setup carries no state mark; a live Work lease
without a bound session is "Preparing" at the one step the rows record; a run
blocked before it started says what its recorded error code means, with the
worker and execution policy in Failure diagnostics; and a session row alone is
"Setup selected". The repo@sha chips and the tool catalog stay on the briefing.

Recognized notification formats get a provider card in place of the generic
byline: HCP Terraform run notifications (recognized from the retained Slack
attachments, harvested in `testdata/slack/hcp-terraform-planning.json`) and
native Grafana webhook alerts. The card promotes a few labelled facts, a textual
state and https-only source links placed after Input details; recognition is a
presentation projection over retained content that proves a format, never a
sender, and it changes nothing about engagement, routing or prompts. Unknown
formats keep the generic card and an expired input loses the recognized card
rather than borrowing a later revision.

An edited or deleted message is its own card at the time it was edited, under
its own message; the message it replaced stays at its own time with its own
text and says "Replaced by an edit" or "Deleted later". The page title still
reads as the conversation does now. The header's state agrees with NEXT
ACTION: work that stopped reads "Needs attention", not "Working".

Each received input's **Input details** open on extracted metadata (source,
event, identifiers, revision, the source event time with its provenance and
the time Ryker recorded it), followed by three independently collapsed
bodies in this order: Raw input, Normalized input, Original message. Raw input
is the adapter's own event payload, stored beside the normalized content in
`ingress_inbox_entries.source_envelope` minus transport credentials, bounded
at 64 KiB and pruned with the other input bodies. The Slack gateway supplies
it; inputs from adapters that do not, and every input that predates the
column, render "Not recorded", and an oversized payload renders as an explicit
omission with its size. The normalized document is never shown as raw.

Full prompt bodies on the Timeline load when their disclosure is opened and
stay loaded across refreshes; a confirmed expiry, redaction or authorization
loss closes the disclosure and removes the body regardless of reading state.
Retained tool result bodies (`output`, `error`, `content`, `locations`) and
model plans follow the same contract, keyed by `activity-<event id>-<field>`;
request evidence uses the same disclosure state on the Timeline. Tool
**arguments** stay prepared, because the compact row a reader scans
— the command it ran, the file it read, the observation it recorded — is
derived from them.

Coop's worker keeps tool arguments and error output on the worker: its
narration names the server and the tool and reports only the status. Ryker
serves its own state tools, so it records each call it answers in
`episode_work_state_tool_calls` (the arguments and the error it returned,
redacted and bounded like retained activity, deleted when the turn's bodies
expire), and the Timeline joins each narrated state-tool call to the recording
of the same tool in the same turn that Ryker received inside the call's window.
A refused call shows what the refusal means in words, with the exact error in
its Error disclosure. A failure with no error to show says why: a worker tool's
error never reaches Ryker, a state-tool call with no recording in a turn that
has others is one Ryker has no record of receiving, and only a state-tool call
from before these recordings is called older.

Every card carries a link to itself built from its own durable evidence key
(`event-activity-<id>`, `event-queue-<input id>`, `story-message-<id>`), never
from its position in the page, so a link keeps resolving as history grows.

Retained history is bounded and says so: the Timeline names how much of each
retained total it is showing and offers "Show earlier activity", which loads
one more bounded page of older activity events (`?events=N`, up to ten pages of
1,000). Older events are added before the ones already read; nothing is dropped
or duplicated. Model-request history follows the same progressive pattern with
"Show earlier requests" (`?calls=N`, up to ten pages of 20). When no further
page exists, the corresponding affordance is absent.

Two background sections follow the answer in reading order while keeping their
own recorded times. Learning waits for the request's Work to come to rest, but a
request can work again while it learns, and reading it later must not make it
look like it happened later. **Learning** shows every
learning attempt whose frozen selection names one of this request's own inputs,
reached through the batch that holds them (`conversation_learning_inputs`), a
relearning batch that chose them, or an attempt's own selection; sharing a
channel is not membership. Each attempt is a model call drawn like routing and
work (`ControlPlane.LearningRequests`, rendered by `EpisodeRequest`): a
**Learning briefing** with the model, the briefing sources (system prompt, the
custom instructions saved with the attempt, the source messages, the prior
topics it could update with links to them, and on a retry the previous attempt's
error) and the Ryker submission (prompt text, loaded when opened, and
response format). Worker sends separately show the runtime instructions co:op
added, with the initial send, restarts and corrections checked against the
worker's retained receipts; they are not messages from the person. Then a result
card headed with the Learning page's own label
for the attempt, the model's reason, what it saved (each topic linked to the
update it wrote), proposed, deferred or why nothing changed, how many of the
messages it read are this request's ("1 of 3 from this request"), the tokens,
cost and timings from the execution ledger, whether Ryker's checks passed, the
raw model response, and Details with the exact identities, fingerprints and
validation and stop receipts. A retry names the attempt it followed and why that
one ended. Retention says what it removed and when instead of drawing empty
briefing rows; the outcome, topics, tokens and cost stay. A message with no
request of its own draws the same Learning chapter on its own page.
**Cleanup** reads the session's own cleanup fields: closing a session is not
removing its workspace, a workspace kept for uncommitted or unpublished work is
not a failure, a session that never bound a remote one had no remote workspace
to delete, and blocked cleanup states that the delivered answer is unaffected.
Each card says what happened in words, and its Details hold the record: the
worker the session was last placed on, the worker and local session ids and
generation, the close request and the revision it closed at, what the removal
plan found (branch, commit, uncommitted changes, unpublished commits, the
working copy's and the plan's fingerprints, the plan request), the receipt, its
fingerprint and the removal request, and the tries, next try and error, with the
error in words on the card and its code and detail in Details.

**Feedback** follows the background chapters when anyone said something about
the request's answers (`Ryker.Feedback`): one card per signal, oldest first, in
the Feedback page's words. A reaction on one of Ryker's messages reads "Reacted 👎";
asking the same thing again, and changing or deleting a message after Ryker
answered it, say so; how routing read the person's next message about the answer
reads "How they felt about the answer" with the reason routing gave. Each card
carries how it landed as a dot and a word (Frustrated, Angry, Asked again,
Neutral, Satisfied, …), who said it, where, and a link to the message it came
from. The operator's own reviews stay in Reviews. A message with no request of
its own, answered by routing itself, draws its Feedback chapter the same way.

**Reviews** closes a request's page once someone has marked how it ended as
reviewed: one card per review (the twenty most recent), each with the note left
and whether it covers the ending the request has now or one before it went on. A
request that ended and is waiting for a review says so in one quiet line
instead; a request still working says nothing about reviews.

The **Incident rooms** page at `/incident-rooms` lists the Slack channels Ryker
opens to work on an incident: one row per room with its state in words (Setting
up, Open, Needs attention, Closing, Closed), its channel, repository, when it opened and a
link to its investigation. A room opens from Ryker's incident offer in Slack, or
by itself for an alert in a channel whose alerts are set to Create automatically,
so the page says how to ask for one instead of offering a create button.
Each room opens at `/incident-rooms/:slug` in the order someone handling the incident needs it: its
state, when it opened and its channel on one line; its facts two to a line
(channel, who can join, the alert thread it was opened from, its environment and
repository, when it opened and last changed); a **Now** card with Ryker's latest
update and its stage, which says so first when the channel is archived, out of
reach or deleted, or the room closed, and where Ryker's reply or note went;
**Investigation**, what Ryker recorded (in the words its timeline cards use) as
rows newest first under day headings, a long record opening in place from three
lines; any code change it proposed; and **Room history**, what happened to the
room and its channel, oldest first. Room, channel, record and request IDs appear
only in one closed Details disclosure. **Close room**, the page's last card, asks first: Ryker
stops its work there, posts a closing note in the channel and the alert thread it came from, and
answers in the channel no more. The Slack channel stays until someone archives it, and a closed
room cannot be reopened.
The list includes requested and blocked rooms before a Slack
channel exists; it is not a directory of local Chat incidents. Room status and
search filters remain in the URL, and committed lifecycle changes refresh the list
and detail views.

The **Follow-ups** page at `/follow-ups` (Automations › Follow-ups) lists work
Ryker paused and will pick up again at a set time or when something happens:
what each follow-up waits for and its state, the request it continues, and when
and where in words. Follow-ups still waiting show by default, soonest first;
`?view=past` shows ended ones, most recently ended first. Relative times refresh with the page; exact UTC times and
internal references stay in each row's closed Details disclosure. A next check
is a polling fallback, not an estimated event arrival. Event-only follow-ups
have no scheduled check or deadline; elapsed times do not mark work complete.
The list shows up to 100 follow-ups in the selected view. Search filters their
readable labels; an exact reference searches all history within that view.
Ryker creates and ends follow-ups itself, so opening, filtering and refreshing
this page never changes one.

## Environments

An **environment** is where Ryker works: the repositories work in it may use and
at most one Emisar account. Each repository in it is read and write or read
only. Every session mounts all of them: a task picks the read and write one it
changes, the first by default, and the others are mounted read-only beside it.
A read-only repository can never be the one a task changes. Slack channels and webhook sources choose an
environment; Chat and every conversation without its own choice use the default
one. An added repository joins no environment until one chooses it (Andrew,
2026-10-03: "envs should not include all repos by default"). There are no
repository groups and no approval routes.

`/environments` leads with how many environments it lists and, once a channel
chose none, how many channels have no environment, linked to Channels. Then one
row per environment, the default first: its name, a Default tag, what it is
for, how many repositories it has and the default one ("3 repositories ·
default acme/api"), its Emisar account, and how many channels and webhook
sources use it. The whole row opens the environment's page,
`/environments/<ref>/edit`; Add an environment opens the same page empty at
`/environments/new`. The form holds the name, description, each added
repository with what work may do in it (read only, or read and write) and a
radio for the default one, the Emisar account and Default environment, which
moves the default in one save. Remove environment is the page's last card: it
asks first and returns to the list, and a removal the settings refuse says who
still uses the environment: "Staging is used by 3 channels and 1 webhook
source. Change them first."

A channel's page changes how Ryker takes part there in place: Conversations
(replies when mentioned, joins relevant conversations or watches quietly),
Alerts (investigates in the thread, offers a room or opens one) and Environment
(the environments and "No environment"), each a select that saves as it changes
through the save the channel's setup in Slack uses, and says so with a small
Saved that fades beside it. The participation and alert choices name the
revision they were drawn from, so a change made in Slack since is not saved
over. Each change redraws Ryker's welcome message in the channel. The code and
Emisar account the environment gives the channel's work sit beside the choice. Rules, guidance and memory
scoped to a repository reach a channel through its environment's default
repository. The Repositories page says which environments each repository is in, and
the Emisar page says which environments use each account and counts, with a link
here, the environments that have none.

**What Ryker knows** shows recent learned topics and conversation summaries as rows.
Each opens its saved record, and longer lists can be browsed from the channel page.
The **Usage** card groups fresh and cached input, output and reasoning below the run
count and total cost. The total includes estimates from saved model rates, marked with ≈,
and shows how many runs could be priced. **Usage & cost** opens the **By channel** breakdown
with the same time window and execution scope.

An environment's editor offers **Check diagnostic access** for its saved settings.
The read-only check lists whether its repositories remain visible to the GitHub App and
whether its saved Emisar key can fetch a fresh tool catalog. It reports missing, paused,
or unavailable access before alerts depend on it, without claiming that every file or log
is readable. Emisar still checks target permissions on each action. Unsaved changes must
be saved before checking; a result for an older settings revision is discarded. After an
access change, start new work in the chosen environment; existing frozen jobs keep their authority.

## Work skills

Open **Work → Skills** to enable a procedure for all Work, including work
without a repository. Open a saved environment to enable additional skills there. Both selections
start empty. Turning off an installation selection leaves any environment selections in effect.

Each newly prepared Work turn, including a continuation, sees the names, descriptions and SHA-256
revisions of its enabled skills. When a procedure fits the request, Ryker reads its saved text
through `read_skill`. **Available skills** on the Work briefing lists the names from that turn.
Expand the briefing for the revisions offered. A **Skill read** entry shows which one Ryker opened.
Routing, completion review, learning and self-analysis have no skill reader and show **None**.
If the skill record is missing, the briefing shows **Not recorded**. A retry keeps the same text after a setting change or a Ryker upgrade.
Skills grant no access to repositories, tools or Emisar actions.

Each Skills row opens the procedure and lists the environments where it is enabled. Each environment links to its settings and shows whether it enables the skill directly, inherits it installation-wide, or both. **Edit procedure** saves a local edition under the same skill name. Bundled skills stay in the catalog when disabled. **Delete skill** removes a pasted or GitHub skill after every scope has disabled it.
Under **Install skill**, paste a complete SKILL.md into **Paste Markdown** or enter a public repository, skill folder, or file link in **GitHub URL**. Preview the document, then install it. New skills start disabled.
Edit a pasted skill from its detail page. For a GitHub import, you can also preview and install the same source again to update it.
Other files, scripts and assets from the repository are outside this Markdown import. Imports
work without a GitHub connection. Disable an import in every scope before removing it.

The first bundled skill, `verify-rollout`, compares the intended release with the revision each
installation serves and checks readiness. Add reviewed procedures under `priv/skills/<name>/SKILL.md`
and list them in `Ryker.Skills` to include them in a release.

## Global and channel instructions

`/instructions` has one installation-wide field, "For every conversation". Below it
the page lists every channel that adds instructions of its own (its name, its words
and an Edit link to that channel's editor), then the preferences and guidance people
confirmed in conversations. Each available Slack channel has its own editor directly
on `/channels/:workspace/:channel`, with a link below it to the instructions for every
conversation. The channel list says which channels have their own instructions, without
excerpts.

Save changes explicitly; Cancel discards the draft. Each field accepts 2,000 Unicode
characters and 8 KiB of UTF-8, preserving line breaks and Markdown. Clear and save
to remove that scope's instructions. A stale edit shows the current saved version
without overwriting it; review the conflict before saving again. Unsaved drafts
survive refresh and are kept per scope in browser tab storage for return navigation
when storage is available. Recovery retains the draft's original revision.

Every new Admission, Work and Learning/relearning request includes a frozen global
and applicable channel snapshot. Channel instructions override only conflicting
global defaults. An authorized task-specific request can override standing style
defaults; current settings take precedence over older recalled Guidance. Instructions
are always supplied, while Guidance is selected when relevant. Neither grants
permissions nor changes participation, source attribution, retention or response
contracts. The model cannot edit these operator settings.

Changes apply to the next newly prepared model turn, including continuing sessions.
Already submitted work and exact transport retries retain their saved instructions.
Clears are explicit empty revisions, not missing history. Request and learning
inspection show the text, scope and revisions actually submitted, through existing
redaction and retention; today's settings never reconstruct an expired request.

## How this page works

Every page the route map serves carries "How this page works": that page's own
help, written for someone who has never seen Ryker, as a title and two to five
short sections (what the page shows, what can be done there, how Ryker uses it,
what to do when something looks wrong, and how to ask Ryker in chat or Slack
where that applies). `ControlPlane.PageHelp` keys the help by route and the
shell renders it once per page as one `<aside id="page-help">`, with no
collapsible heading, and one quiet 44px button at the top right of the page
(a question mark; a cross while the help shows) that shows or hides all of it.
`PageHelpTest` fails on a routed page without help, on help that outlives its
page, and on Ryker's internal words ("episode", "custody", "digest", …) in the
help.

From 1280px wide the help is a sticky 272px column at the right of the page and
the page keeps its own width beside it; hidden, the page takes the full width.
Below 1280px it opens as a panel over the page from the right edge, the whole
screen on a phone, and the same button (or Escape) closes it. From 801px every
page keeps a 64px gutter at its right edge for the button, so it never covers a
page's own actions; on a phone it sits in the top bar, opposite the mark.

The browser remembers the choice in localStorage, separately for the wide
layout and the narrow one, so hiding the column on a laptop never covers a
phone's page with help; a first visit shows it on a wide screen and keeps it
closed on a narrow one. The state is `data-page-help` on `<html>`, outside
anything LiveView patches, so it holds across live navigation.
`page-help-early.js`, a classic script in the root layout's `<head>`, sets it
from the stored choice before the first paint, so the page never flashes the
other way; `page-help.mjs` owns the button and keeps its label through live
updates. The panel replaced the one-line how-to hints that sat under a few lists
("To open one, ask Ryker in the alert's Slack thread…"): no page explains itself
in its body, while an empty state still says what would put something in the
list. Every empty state is the Kit's (`Kit.empty/1`): an icon for what would be
there, a title, one sentence and the action that fills it, centred in a dashed
box for an empty page, list or table, a smaller one for an empty part of a
longer page, and no box inside a frame that already holds it, so it reads as
empty before anyone reads it. `PageConsistencyTest` renders a sample of empty
pages and fails on an empty state drawn any other way.

## Why this exists

The Slack App Home is the wrong surface for most of this and cannot be fixed by
writing it better. Block Kit allows ten fields in a section, rejects a view when
two buttons share an action id, and has no table, no sort, no filter and no
pagination. The content is lists of twenty-one blocked items, thirty retained
workspaces and a hundred failures. Slack renders an alert well; it cannot render
a workbench.

So the two surfaces split by job:

| Surface | Job | Good at |
|---|---|---|
| Slack App Home | "Does anything need me right now?" | Three items, tap to jump, already where the operator is |
| Control plane | "What happened, why, and what do I do about it?" | Lists, history, detail, triage, configuration |

The App Home stays as it is. Nothing here replaces it.

## Audience

The people who run one Ryker installation: whoever runs it on their own
machine, its operators in Slack, and the people they invite, such as a client
team. Not multi-tenant: there are no accounts or roles, and everyone signed in
to an install's console can see and change everything in it.

## Reach and trust

**Published on `127.0.0.1` only**, on the port Ryker already serves
(`RYKER_CONTROL_BIND` and `RYKER_CONTROL_PORT` in `.ryker/compose.env`); Ryker does not
start with any other bind. Reached in a browser on the same machine, or
through a tunnel such as Cloudflare Tunnel, Tailscale Serve or SSH. Inside
Compose the console listens on its container interface,
so it admits only its own loopback and the address published traffic arrives
from, the network gateway (`RYKER_CONTROL_PEER`, 172.30.42.1 by default). Every
other container on that network is refused, including the boxes the worker runs
model work in: until 2026-10-04 any of them could open the console.

Ryker never binds to the tailnet itself: the tailnet carries tagged service
devices, so a bind without an identity check would put production episode
content, evidence and prompts in reach of any node on it.

**Everyone signs in** (`Ryker.ConsoleAccess`, operations.md, "Signing in"). A
tunnel's requests arrive the same way a browser on the host does, so where a
request came from says nothing about who sent it (Andrew, 2026-10-13: "CF/Tailscale
should be only used for tunneling by default"). A one-time link signs one person
in on one browser for 30 days from its last use: Ryker's operators get one from
Slack (`/ryker sign-in`, or Open the console in App Home), the host prints one
for its owner (`scripts/compose.sh sign-in`), and anyone signed in can invite
someone on Settings › Access. Opening a link changes nothing until its page's
button is pressed, since Slack opens links to preview them. Health and readiness
need no sign-in, and metrics answer without one only at a loopback name. What a
person changes is recorded as `control-plane:<how>:<login>`: `slack_operator`,
`invite` or `owner` for a link's session.

A service that publishes the console can name a person instead of a link. Under
Cloudflare Access (operations.md, "The console through Cloudflare"), a request at
the published host with a token Access signed for the application names its
email: Ryker checks the signature against the team's keys, the application's
audience tag, the team as issuer and the token's lifetime, and records what they
change as `control-plane:cloudflare:<email>`. Under Tailscale Serve, a request at
a `*.ts.net` published host names the tailnet user Serve put in
`Tailscale-User-Login` and `Tailscale-User-Name`, replacing any a client sent;
what they change is recorded as `control-plane:tailscale:<login>`. Serve's
headers are not signed, so Ryker reads them at no other name: through any other
tunnel, anyone could send them.

Consequences to respect:
- **Destructive steps ask first.** Settings save from their forms, and anything
  that removes, disconnects, discards or acts on work asks before it does,
  because there is no second factor behind any of them.
- **Secrets never render.** The same redaction the Slack path uses applies
  before anything reaches a template.
- **No external assets.** No CDN fonts, no analytics, no telemetry. The page
  must render with the network off, and nothing about production work should
  leave the machine.

## Information architecture

Each page answers one question. The sidebar lists the pages
(`lib/ryker/control_plane/navigation.ex`) and "What each page shows", below,
describes every one. The sections here explain the pages whose design needed
more than a row of that table. There is no Audit page: the audit trail is kept,
with its own retention limit, but has no list of its own.

### Failures — "what stopped, does it matter, and will retrying help?"

Work Ryker could not finish on its own, at `/failures`. On 2026-09-24 the page
showed "Working-copy cleanup stopped" over a big "Resume cleanup" button, and
nobody could tell what the button did, whether it would work, or why Ryker
could not do it itself. Every row and page now answers those questions.

- **Affects people** lists requests that may need a reply, update or result.
  **Automated notices** covers tasks whose recorded inputs are all ambient
  Slack bot or app messages or GitHub system events. A human message keeps
  a request in the first group. **Housekeeping** covers background work
  such as cleanup. All three groups retain their details and recovery actions.
- **Leave it** removes that exact stopped task from Failures and the attention
  lists in Activity, operator status and Slack App Home. A different turn,
  request version or recorded error brings it back. The raw blocked count
  still includes it. During upgrade, an earlier acknowledgement carries over
  only when the same owner and turn were already stopped at the time of the
  decision and the saved cause matches. Ryker keeps the original decision.
- A row names what stopped in plain words, says with a dot and a word whether
  a retry should work (Retry should work · Needs you · Fix needed first ·
  Retry won't help · Retrying on its own), says who is affected and why Ryker
  stopped, and says under its facts what its button does before it is pressed
- A retry that cannot work yet is never a row's button: the row says what has
  to change first and links to where to change it (Slack itself, an
  integration's page, the code-editing setup, worker storage measurements)
- Whether a retry should work is read cheaply when the page renders: whether
  the worker that holds a session reports and still runs the session's exact
  policy version (saving a finished result needs it; cleanup and stops go to
  that worker whatever version it runs), whether Ryker is back in the Slack
  channel, whether Slack's or Emisar's credential was saved again after the
  failure, whether any worker reports, whether the repository can publish now
- A failure's own page has What happened, What it affects, What Ryker tried
  (its automatic retries and why it stopped on its own), What you can do (each
  option with what it does and whether it should work, including what happens
  if nobody acts) and a closed Technical details with the saved code, Slack's
  own error word from a closed list, references and a digest of the stored
  diagnostic, never the diagnostic itself
- Confirmation pages repeat the same sentence: what the step does, then
  whether it should work. `FailureExplanation` owns the words for all three
- Confirmed recovery for each typed custody owner: blocked admission picks up
  its frozen run or decides afresh; blocked Work transfers to a fresh logical
  turn, or finishes saving a completed result without running the model;
  delivery retries its exact accepted intent; Slack repaint and incident-room
  setup continue from their durable targets; Emisar resumes read-only
  monitoring of the same governed request; cleanup resumes its exact blocked
  phase
- After a successful GitHub delivery poll, Ryker checks at most one stopped
  GitHub review every five minutes. If admission exhausted its attempts on a
  stale set of active tasks before any model run, Ryker checks the pull request
  and the App's latest verdict. A later closure or verdict on the current
  commit ends that request, including a re-review triggered by an inline fix
  report. Ryker never replays that comment. An outstanding review request
  from a pull request event on its original open commit can return to routing
  once, after checking the sender's access, the original assignment or
  objection, the absence of another verdict and the saved placement.
  An acknowledged or withdrawn request stays stopped.
- A revision-only Work review can close automatically
  when the worker confirmed that no run started and the same App has approved
  or requested changes on the open pull request's current, different commit.
  Ryker rechecks ownership, review authority and inputs before closing and
  records the original failure and native verdict together. A human stop,
  new input, saved answer or missing proof leaves the work alone. This check
  never starts another turn or posts a review.
- Publications have no generic retry: they retry on their own about once a
  minute, so the page names the cause and the fix, and the task card owns
  Retry, Review latest state and Discard. A publication whose worker session
  closed for good is discarded by Ryker itself with that reason and is not
  listed, and a publication whose phase later succeeds leaves the list
- A message whose reading run was stopped is not listed: Ryker reads it
  again with a fresh run on its own. Only one whose runs kept stopping
  through the whole retry budget is listed, and its retry starts one more
  fresh run
- An incident room whose channel is deleted closes itself and its
  investigation, and neither is listed. While Ryker is closing it, its task
  never reads as waiting for the room to come back. A reply it still owed the
  room is posted in the alert thread the room was opened from instead: while
  Ryker moves it, its row says so and offers no retry, and one Slack refuses
  there for good is listed as a reply for that thread, whose retry posts it
  there
- A stop (Stop, closing a request, or a new message replacing a run) that its
  worker has not confirmed after eight attempts is listed with no retry of its
  own, because Ryker is still retrying: the row names the worker holding the
  run and, when it is not reporting, links to where to bring it back. It leaves
  the list once the stop finishes, including when that worker is removed
- Link to the request each failure belongs to
- Newest first, a hundred to a page; older failures are the next page and are
  never cut without a word. Every kind is read newest first
- An Emisar approval a task waits for is listed while its account's approval
  monitoring is off or Ryker has no usable token for it, with the fix on the
  Emisar page and no retry; it leaves the list once the account is fixed.
  Replacing the token watches again every approval Emisar stopped for refusing
  the old one. A watch whose task was closed is closed by the monitor with its
  reason and kept as history, never listed

**Source:** ingress, episode Work, delivery, Slack interaction/incident, Emisar,
publication and retention custody tables, with fleet workers and placements,
Slack channel membership and credential metadata for whether a retry should
work.

### Working copies — "what is still held, and why?"

Every repository checkout a task worked in, at `/working-copies`, with what
cleanup does next in plain words. A kept copy states what prevents removal:
uncommitted changes, possibly unpublished commits, or a worker that stopped
answering. Dirty copies are checked again later. Copies kept for unpublished
commits are reconsidered after publication or when their recorded state matches
their original read-only source; removal still requires a fresh worker plan.
Blocked cleanup offers a person a retry after the cause is repaired. Background learning sessions
hold no checkout; `/memory/learning` lists them.

- Each worker shows storage in use and space available for cleanup. The bar shows
  the share of those measured bytes that can be freed. Each worker shows its
  measurement time, reclaimed space, stale reports and paused allocations. The
  cleanup budget and target appear below the workers. A missing measurement is unknown.
- "Ready for cleanup" lists what the janitor will do next, oldest first;
  current copies are shown 25 at a time, newest change first, with the full count.
  Removed copies have their own paginated view (`/working-copies?view=removed`)
- Resume cleanup restores only the exact cleanup phase captured when
  automation blocked. It keeps the frozen Coop session identity, clears the
  bounded retry state, and records the operator action atomically
- Discard unmerged is offered only for a clean copy that may contain
  unpublished commits. It requests a fresh exact Coop plan with
  unmerged acceptance. Discard changes is offered for a copy kept because it
  has uncommitted changes; its plan accepts those changes and any unmerged
  commits the copy also holds. Automation never accepts dirty work. It accepts
  unmerged commits only with publication proof or a validated read-only source
  whose original commit exactly matches the fresh, clean, stopped worker plan.
  The original PR's commits alone therefore do not keep an untouched review copy
- Publication remains a task/publication workflow, not a cleanup shortcut.
  The Working copies page never invents a publish or generic rerun action
- A row with no provably safe transition says why and has no dead control

**Source:** `episode_work_sessions` with their retention custody
(`Ryker.Retention.Custody`), joined to the episode or learning run each session
belonged to, and the fleet's workers for where each copy lives.

### Routing and response checks

An episode's Routing section shows the saved briefing, activity, decision and
reason for each incoming message. Response checks appear as individual events
in the same timeline. Each model call's card opens its full retained artifacts
in place; there is no separate request inspector or second timeline.

Usage compares work classes and models using the execution ledger: runs, failures,
elapsed model time, and retained response corrections. Provider retries are not
counted as response corrections. Credentialed evaluation results remain in their
recorded reports and are not presented as live-traffic quality scores.

### Settings — "how is it set up, and what is that costing me?"

- Editors for the product decisions: Slack, GitHub and Emisar connections,
  repositories, environments, GitHub repository bindings, what each kind of work
  may do, where work runs (the worker install), publication
  identity, the weekly report, learning, retention horizons and optional token
  rates. Each section saves explicitly at the revision it was read at, keeps its
  draft when a save is refused, and shows what is saved now when another writer
  got there first
- Models: each kind of work keeps an ordered list of up to four models, each a
  provider, model, reasoning effort and account. The first is used; Coop moves to
  the next when one hits a usage limit or its account's sign-in fails. The
  controller freezes that ordered list into each new job. A save applies to new
  jobs on bundled and remote workers, without rewriting worker configuration. Models are offered
  from Model prices, so a Claude model appears once its `claude:` price is saved.
  Each model has its own reasoning efforts, including in presets. Switching models keeps
  the effort if supported, otherwise the editor asks for a new choice. The usage filters
  include Max, Ultra and Persistent.
  Model accounts lists each `provider@name`. Open account access to save an API key or
  paste an encrypted account bundle from Coop into Ryker. Provider keys and OAuth tokens remain encrypted
  on the controller; workers receive temporary proxy access for their leased job.
  Replacing or removing access invalidates running grants. A missing account is reported
  for the affected job. A new fallback starts as
  the same model on the next listed account the list does not use yet, never as
  a copy Save would refuse. Conversation, standard and deep work must use the
  same accounts in the same order so a rotation does not widen the job's authority,
  so they share the Requests card and its Save with routing. The Other work card
  covers initial PR reviews, contributor, scheduled, incident and learning work.
  Automatic PR rechecks use Standard work unless a review preset covers all rounds.
  Selecting a preset hides the corresponding model list and preserves its draft.
  Each list is a bordered box of
  numbered rows under the column names Model, Reasoning effort and Account, each row
  with its move and remove buttons, and Add fallback as its last row.
  Each category shows its measured live runs in the last 7 and 30 days and
  when it was last used in that period, updating as usage arrives without
  replacing an unsaved draft. Counts follow the executed policy, include retries
  and earlier model choices, and exclude shadow and unmeasured attempts.
  Conversation includes repository-free work; Standard includes repository
  knowledge, and Learning includes self-analysis. Missing category history is
  reported separately instead of guessed from the model name.
  Model accounts is the same box: a row per account with its remove button and
  Add account as its last row. A row says what is wrong with it as it is
  typed, once it can no longer become `provider@name`, and removing an account
  a saved model still runs on is refused with a sentence naming those models
  and their kinds of work. Under each saved account are the limits its provider
  last reported, a line per window ("5-hour limit · 18% left · resets in 42
  min", credits in the provider's own units, extra resets and when they expire),
  then the plan and when the worker checked. The worker reads its providers with
  its own sign-ins at most every five minutes and sends the report in its poll
  (`account_usage`, `Ryker.CoopFleet.AccountUsage`); a check over twenty minutes
  old, or one whose latest read failed, reads "may be out of date", and an
  account with nothing reported reads "Limit unavailable". The figures count use
  outside Ryker and stay apart from the run counts above. A model whose account
  has used up a window says so under its account choice. A report Ryker cannot
  read is dropped, never a refused poll
- Settings explain themselves in plain words: each kind of work says under its
  title where Ryker uses its models, as the code decides it; Advanced opens with what
  a worker is, and lets the operator choose an enrolled worker install. There is no local
  policy catalog or policy editor: Ryker supplies each job's code and settings
- Add opens its form on a page of its own, in one card under a title that
  says what it adds and the way back to its list. A list whose rows each have
  a page of their own (environments, channels, repositories, Emisar accounts,
  prices, webhook sources, schedules, topics, failures) opens it from anywhere
  on the row, and the row carries no buttons: the item's page holds everything
  that can be done to it, and removing it comes last, in its own card
  (`Kit.remove_card/1`), which asks first. A section whose only job is a form,
  such as the Slack tokens or the GitHub App credentials, shows its fields
  rather than a disclosure
- A sub-page, such as one failure, schedule, incident room, channel, topic or
  learning batch, leads back to the page it belongs to with `Kit.back/1`:
  "← All failures" above its title, in the same place on every one, and a
  request's Timeline back to Activity. The requests behind a Usage figure lead
  back to Usage the same way
- A row that carries its own buttons, such as a fact with Forget or a rule
  with Pause, shows its state beside its
  name, never against the buttons; `Kit.entity_row/1` places it from whether
  the row has any. A state that needs saying why carries it as a hint the app's tooltip
  shows on hover and focus
- Every Integrations and Settings page, and Instructions, gives each part its
  own card (`Kit.section_card/1`), as the Emisar portal's settings do: its
  title, one sentence, its controls, and the button that saves them under a
  hairline, with the same space between cards. The integration pages open with
  a Connection card; on the Slack page New channels and Incident rooms are
  separate cards, each with its own Save, and Models is the Requests, Other
  work and Model accounts cards. A channel's page is cards too. A page that is
  one part, such as Data retention, Model prices or either overview, is one
  card without a title under the page title
- Worker job settings belong to Ryker: model, execution mode, environment, tools,
  networking and limits. Digests are derived, never typed. Each session freezes
  those settings before placement; later edits do not repoint it. Workers are
  eligible by capability and capacity, not advertised policy names. An environment
  configures each kind of work once per read/write repository, since read-only repositories
  are available only as companions
- Saved revision and running revision as two separate facts, with the reason a
  saved revision could not be applied
- Which deployment credentials are configured, missing or unusable — presence
  only, never values
- Channels: participation mode, proactive, shadow, environment, alert
  policy — proactive and shadow are the only two a slash command still sets;
  participation, alerts and the environment are also chosen on the channel's
  page, and the rest are set by the channel setup conversation in that channel
- Preferences and standing rules with scope and expiry
- Schedules, with next occurrence and catch-up policy

**Source:** `installation_settings` and the typed settings tables beside it,
`slack_channel_configurations`, `operator_behaviors` (preferences, guidance and
standing rules) and `episode_schedules`. There is no application configuration
file.

### Usage — "what is it spending?"

Tokens, over a selectable window (24h, 7d, 30d, everything), broken down by:
- Provider and model
- Channel, repository and episode kind
- Work type, named for what the execution bought rather than for the router's
  internal taxonomy: Routing (the admission decision), Conversation,
  Investigation and Deep investigation (the three compute tiers admission
  chooses between), and Learning (the background memory learner). Follow-on
  Work turns carry no admission decision, so they are typed by their turn
  family instead: continuation, resumed work, task, event wait, scheduled run,
  publication follow-up, approval and rerun. Every Coop turn Ryker submits is one
  ledger row whose counters are Coop's cumulative figures for that turn,
  including schema and semantic repairs.
- Cache hit rate: cached input over all input read
- A daily trend, inline SVG rendered server-side

The page leads with its totals as counts, then the daily trend and where the
time went, then one table per breakdown: one header row, every column named
once ("Fresh in", "Cached in") and figures right-aligned.

The page opens on live work, like Activity; all work and evaluations are one
choice away. Every row leads with the requests it counts and links into
Activity filtered to it, where the list holds exactly that many: each episode,
and each message routing read that never became one. Learning belongs to no
request, so its rows lead with how many times it ran. A breakdown that cannot
be opened says which model costs the most and gives no route to a single turn
of it.

Cost prefers what the provider reported through Coop. For rows that reported
tokens but no money, the rates under **Settings › Model prices** supply an
estimate; the cost figure adds the two, the page lists the saved prices it used
under "Rates used for estimates" (with the day each began when a model had two
in the period), and a row with neither says "Not measured". Wall clock reads each turn's queued, provider and
host spans and averages only over timed turns; a window with none says "nothing timed" rather
than inventing an instant.

**Source:** `execution_usage` (`Ryker.Accounting`), one compact row per Coop
turn of routing, Work, learning, self-analysis and repository knowledge, each
with its kind, the episode and session it belongs to, and what the provider
measured.

Two figures are counted separately everywhere: how many attempts are in a group,
and how many of them a provider actually measured. Zero tokens and "nobody
measured this" are different facts and are drawn differently, down to the trend,
where a day that ran unmeasured attempts gets its own mark rather than an absent
bar.

## Data gaps

Usage is only as complete as the active adapter. Token counters and
provider-reported USD cost are durable per turn when Coop receives them. An
adapter may report tokens without money, or neither; those gaps remain explicit
instead of being rendered as zero spend. Coop keeps no counters for a turn that
fails or is cancelled before it stages a candidate, so such executions appear
with no token report rather than with the tokens the provider actually
consumed.

### Cost — reported first, estimated only as a fallback

Coop normalizes ACP's cumulative USD counter into a durable per-turn delta, and
Ryker totals those reported amounts without re-pricing them. This is the
authoritative money figure when the adapter supplies one.

For adapters that report tokens but not money, the versioned rates under
**Settings › Model prices** supply an estimate: USD per million input, cached
input, output and reasoning tokens, each with the day it starts and where it
came from. A price names its provider and model joined by a colon
(`codex:gpt-5.6-sol`); an execution uses the price saved for its provider and
model (its target without the effort and account) with the latest start day on
or before the UTC day it was recorded, so a new price never reprices earlier
work. Reasoning is charged only at a reasoning rate of its own: Codex and
Claude count it in output, so their prices leave it empty. The usage ledger,
the request timeline's per-call cost and "Rates used for estimates" all read
the saved prices through `Ryker.Accounting.Pricing`. An unpriced model reports
**no estimate, not a zero**, and the Models page warns about it.

A new installation starts with prices for the models Ryker offers; after that
only the saved prices count. Provider-reported money always wins; removing a
rate leaves turns that reported no money unpriced.

**Cost per resolved request** divides priced spend in the selected window on currently
completed requests by the number of those requests with a price. It includes earlier
attempts in the window. Open and cancelled requests and background learning stay in
overall spend. **By work type** groups reruns by the reason saved when the previous
turn handed over the work. The cost belongs to the new execution. A rerun can deliver
a successful answer.

### What the work produced

**Work outcomes** and **By automation source** cover Work executions in the selected
period and mode. Open a row to inspect its requests in Activity. The opening message
names the automation source for subsequent attempts, including waits and retries.
Averages use only requests with a price. The groups overlap, so adding them would
count some spend twice.

- **Deployment checks** counts completed requests marked as rollout or apply checks
  at admission. A settled turn must have inspected supporting evidence and, when it
  replied, cited it. A readiness notice alone cannot qualify. This measures checks,
  regardless of whether the deployment was healthy.
- **Supported findings** counts separate explained findings backed by inspected
  evidence or a diagnosis an operator confirmed. Linked copies and findings filed
  on the timeline are excluded. A request with two findings contributes its cost
  once and two findings to the average.
- **No new finding** covers completed requests with no retained finding beyond
  routine checkpoints on those turns. Pruned history cannot establish this.
- **Superseded work** charges only the replaced turns, even if a later turn succeeded.

The lookup count compares completed Emisar action lookups and GitHub reads on the
selected turns by tool and saved, redacted arguments in the same conversation, mode,
environment, connection, account and repository. It counts each call after the
first, including legitimate refreshes. The wait figure measures how much recorded worker queue time
for requests from people overlapped automation running in the same mode. Overlapping
jobs count once per wait. The timing alone cannot tell which job caused a delay.

### Wall-clock — recorded per attempt, except the split inside the provider

The execution ledger (`execution_usage`) records `usage_queued_ms`,
`usage_provider_ms` and `usage_host_ms` for each Coop turn, beside its token
counters.

Three spans, because there are three places a turn waits and they fail
independently and are fixed differently:

- **Queued** — Coop holding the turn before a provider picked it up: a busy
  session, or an exhausted ladder.
- **Provider** — the provider working.
- **Host** — Ryker not yet having noticed the turn finished. It polls, so
  that gap is real, is nobody else's, and is the one span this repository can fix
  on its own.

Averages divide by the turns whose timing was recorded (`timing_recorded`),
because zero milliseconds is ambiguous between "instant" and "unmeasured". A
turn that failed while still queued carries no start time, contributes no span,
and is kept out of the divisor rather than dragging every average toward a
duration no turn actually took.

**Provider time is not split into inference and tool calls, and cannot be from
here.** Coop's turn record carries `queued_at`, `started_at` and `finished_at`
and nothing between them, and its activity states (`starting`, `running`,
`parked`, `cancelling`) are session lifecycle rather than what the model is
doing. Splitting that span would mean inventing the boundary, and an invented
split in a latency report is a guess wearing a measurement's clothes. Closing it
needs per-tool-call timing on Coop's turn record — a change in that repository,
the same as the token counts.

## What each page shows

Only backed projections appear in navigation.

| Page | Wired |
|---|---|
| Chat (`/conversations`) | Live, with durable messages/files, generated-image delivery, the exact Slack chat tool schemas through a local-only adapter, reactions, confirmed extra posts, native cards/actions, episode custody, and same-session continuation |
| Activity (`/`) and Timeline (`/timeline/:id`) | Live: the counts that lead Activity (in progress, needs you), bounded search, the All · Needs you · In progress · Finished views and filters, pagination, and one timeline per request with its lifecycle and typed state records. There is no separate Overview or Episodes page |
| Incident rooms list and detail | Live, with bounded search, Slack-room lifecycle, linked source and investigation episodes, typed evidence records, and sanitized publication state; a room's page reads as an incident report and can close the room |
| Schedules list and detail | Live, with bounded search, confirmed run-now, direct-conversation replacement, recurrence and authority, destination, trigger kind, live next-run countdowns in days/hours/minutes (exact local and UTC times on hover), child execution state and timing, attempts, sanitized failures, and dispatched or missed occurrence history |
| Follow-ups (`/follow-ups`) | Live, with active-first bounded search, readable target/condition/request, relative timing and exact UTC timestamps, accurate event/timer resolution, without a technical Details disclosure or raw source payloads |
| Environments | Live: how many environments there are and how many channels chose none; each environment with how many repositories it has and the default one, its Emisar account and how many channels and webhook sources use it, the default first, each row opening the environment's page; that page (and Add an environment's, empty) is its form: name, description, each repository with read only or read and write and a radio for the default one, the Emisar account and Default environment; Remove environment, the page's last card, asks first and names who still uses the environment when it is refused |
| Channels list and detail | Live: the channels Ryker is in (In use/All, search by name or environment) and how it takes part in each, in plain words, with the environment its work runs in, each row opening the channel's page; one page per channel with how Ryker takes part and its environment chosen in place, beside the code and Emisar account that environment gives it, when Ryker joined and Open in Slack, and when its settings last changed and by whom (never a Slack ID); its own instructions, what applies there (rules, saved instructions, facts) and where each comes from, what Ryker learned, schedules, recent work and usage, each list paged on its own; and Leave channel, the last card, which asks first, has Slack take Ryker out and keeps its history and settings for a later invite |
| Repositories | Live: each repository as Ready, Setting up, Not fully added or Needs attention with its one next step, which environments it is in, where it is used, the last code Ryker used, and where its knowledge stands (Knowledge updated with its date, Writing knowledge, an outline, or why the last step failed), each row opening the repository's page at `/repositories/<ref>`. That page holds, in cards: What to do, with Retry setup for a stopped setup or Add it again for one whose adding stopped half-way; Knowledge, the document Ryker keeps (Ryker writes nothing to the repository), who wrote it and when, why, and its daily checks, with Refresh knowledge, which asks first and has a model read the repository again now; Where it is used (its environments, channels, schedules, tasks and requests); GitHub (access, permissions, allowed actions, and events), Pull request approvals (a per-repository checkbox with inline save feedback and confirmation before enabling approvals); Code (the last code a task used); and Remove repository, last, which asks first, takes it out of every environment and webhook deployment report, deletes its GitHub binding and the mirror Ryker keeps of it and stops its setup, while its requests stay, then returns to the list. Add repositories, the list's one action, is its own page at `/repositories/new`: it lists what the connected GitHub App can reach as it opens and again on Refresh, and an added repository joins no environment until one chooses it |
| Failures | Live, with typed confirmed recovery for admission, Work, delivery, Slack repaint/incident, Emisar monitoring, and retention custody; each failure says what stopped, whether a retry would help and what waits behind it, shows its saved code when Ryker has no words for it, and can be left (Leave it) while it fails the same way |
| Working copies | Live, with worker storage, audited cleanup rearm and explicit safe discard |
| Usage | Filtered execution ledger, cost and timing, plus work-class/model comparisons and retained response corrections |
| Findings | Search investigation conclusions by text and status, then open one to read its reason, evidence and original request. Routine checkpoints stay on the request timeline. **Keep on timeline only** files an existing finding there. **Filed on timeline** lets an operator restore it. **Group with related finding** preserves each original and its citations, with one list entry for findings about the same verified occurrence under matching visibility and environment. Ryker groups exact repeats with matching evidence automatically. Open a grouped record to ungroup it. Both changes keep the original payload and review history. **Mark explained** links an open question to an evidence-backed explanation in the same investigation. Earlier acknowledgements without a recorded explanation are labelled. **Forget finding** stops using the finding. |
| Rules | Live, with search and Current/Past views (`?view=past`, as on Schedules and Follow-ups), paginated confirmed rules in plain words (when a rule acts, who can set it off, repository, expiry, usage), each row opening `/rules/<id>` with the full instructions, conditions and that rule’s recent matches; original conversation and confirmed pause/resume/delete |
| Instructions | Live global editor, the channels that add their own instructions, and the preferences and guidance confirmed in conversations (All/Preferences/Guidance and Current/Past views, where each applies, expiry, usage) with confirmed pause/resume/delete |
| Feedback | `/feedback`, its own place in the sidebar since 2026-09-28: what people told Ryker about its answers, by kind, frustrated first (Frustrated, Asked again, Edited or deleted, Neutral, Satisfied, Reviewed), and over time. It leads with how much feedback there is and how much of each kind, each count opening that kind's own page; then By day: a chart of the latest days with any, a bar a day stacked negative, neutral and positive, over a table with a column a kind; then the newest few of each kind with "All N" when there are more. Each row names the request as Activity does and opens its Timeline, says how it landed as a dot and a word with what that means on hover, what was said or done (the reason routing read, the emoji, the review note), who, where, and the message it came from. One kind is a page of its own (`?category=frustrated`), newest first under day headings, fifty to a page, with "← All feedback" above its title; search matches a reason, a note or an emoji and the request's name, and stays on the kind it was typed on. All, Negative and Positive (`?tone=negative`) narrow the whole page to the feedback that went that way (negative: frustrated, asked again, edited or deleted; positive: satisfied), and a search stays on the one chosen. The page is built from Kit parts only and redraws when feedback is recorded. Under its counts, What to fix says how many requests people were unhappy with are to decide, accepted and dismissed, and how those to decide split by what went wrong. What to fix (`/feedback/fix`) is a sub-page with "← All feedback" above its title: under its counts, a Last 7 days line says in words what the past week brought (the requests found, by diagnosis or still to analyze, and how many were accepted or dismissed; a quiet week says so), then each such request once, with Ryker's own diagnosis (host bug, prompt bug, model mistake, not a problem or unclear, where and how sure) as the state beside its name, what went wrong, and "Ryker should have" as a fact under it, newest day first and surest first within a day. A request with none of the person's words says why on hover over Not analyzed (deleted or expired, no words such as a file or an empty review, or no person at all such as an alert), and a GitHub request's row says it cannot be kept as an eval case yet. To decide, Accepted and Dismissed views, the category counts narrowing each; Accept as eval case and Dismiss, each asking first in a confirmation over the page; and Download eval cases opposite the title once one is accepted ([Testing](testing.md#eval-cases-from-feedback)). |
| Memory | Five pages beside Findings. Facts lists confirmed facts, their scope and how often they were used. Awaiting confirmation opens the original request for each delivered proposal. Needs review lets operators correct stale facts and merge duplicates. Learned: topics and conversation summaries with their source messages; a topic Ryker stopped using says why on hover over Not used, and each topic's row opens its page. One topic is a page of its own under its name: whether Ryker uses it, its text, its facts, relearning when its sources are gone, its update history with each update linked to the Timeline learning card that wrote it, and Forget topic, the last card, which asks first. Learning: whether background learning runs here, what waits, batches that need attention, recent passes by outcome, handovers that were not saved, and learning worker sessions, with the on/off switch opposite the list's title (turning it off asks first). One batch is a page of its own: its state and facts, what happened, what Ryker learned (the model's reason in its own words and each topic it created, updated or left as it was, with its key and summary, each opening the topic, and a link to the attempt's card on the Timeline), what you can do (one more start, relearn or forget the topic it stopped on, or drop the batch, each confirmed and audited) and its attempts, each linked to its Timeline learning card. People (`/memory/people`): what people said about themselves, such as a birthday or the name they go by, which background learning keeps without anyone approving it: one row a person, opening their page (`?person=<ref>`, "← All people"), which lists each thing with where it was said, where it may be used and a link to the message, then Forget this person, the last card, which asks first; nothing they said before brings it back. Cases (`/memory/cases`): evidence-backed diagnoses and outcomes kept when requests finish (the problem, the cause it found, what it checked and how it ended), which later requests about the same problem read: one row a case, searchable, opening its page (`?case=<id>`, "← All cases"), whose last card, Forget case, asks first, erases the case's words and keeps that it was kept, marked forgotten |
| Setup | Live onboarding at `/setup`: the six required steps as an ordered list with one open step (why it matters, what it needs, about how long, one action), the Slack-side steps checked off when Ryker notices them, the channel's environment chosen on the channel's page (done once a joined channel has one; adding a repository creates the Default environment, so there is no step for that), Emisar as the one recommended step with its own panel that never blocks ready, and a calm ready state; the sidebar keeps a way back while required steps are open |
| Integrations | Live: an overview of Slack, GitHub, Emisar and webhooks, each with its state in words, what it gives Ryker and what is connected, each row opening the integration's page to connect, repair, manage or disconnect it (disconnects and removals ask first); each Emisar account says which environments use it and opens its own page (name, key, New work with Pause or Resume, approval monitoring, Remove account last), and the environments without one are counted with a link to Environments; each webhook source opens its page with its address to copy, its form and Remove source last, and Add signing credential opens its own page (`/integrations/webhooks/credentials/new`) for the shared secret a sender signs with |
| Settings | Live: an overview of Models, Data retention, Model prices, Weekly report, Access and Advanced; Access (`/settings/access`) says how operators sign in from Slack, invites someone outside Slack with a link shown once, lists the invites not used yet with Withdraw, and lists the browsers signed in with Sign out; each with what it sets and what it is set to now (the models in use, how many days data is kept, how many prices, when and where the weekly report posts or Off, where work runs), and each page's live editors for every product decision; Weekly report (`/settings/report`) shows the shared schedule and a row per Work environment with its enable checkbox and saved Slack channel. Use Preview on a row to read that environment's report and send a labeled test to its saved channel without advancing the schedule ([Weekly report](operations.md#weekly-report)); Data retention also turns keeping routing examples and, separately, work examples for training on or off and downloads each as JSON Lines ([Training data](training-data.md)), each with explicit Save/Cancel, preserved drafts, revision conflicts, and saved-versus-running state; each kind of work says under its title where Ryker uses its models; the local routing model has its own page (`/settings/models/local-routing`) with how its answers compare with the provider's and what to do next; Model prices leads with how many prices it holds, each row opening its price's page with Remove price last, and Add price opposite the title; Advanced says in plain words where work runs and what each kind of work may do, then Running now: the Ryker version and each worker's state, Coop version, free work slots and free disk against the line where it stops taking new work, with why when it has stopped; when tasks that change code cannot run, a card above says so and what to check. Secrets, endpoints, callbacks, and raw policy documents are never shown, and credentials appear only as configured, missing or unusable |

Every administrative action is a POST behind a native two-step confirm and
writes its store transition and audit row in the same act, attributed to the
person who confirmed it (`control-plane:<how>:<login>`, for the way they signed
in; `control-plane:local` before sign-in existed). A direct-conversation message is intentionally a
single CSRF-protected POST: it is an ordinary user input, not an administrative
state mutation or a shortcut to the model.

New instructions go through the conversation and confirmed-offer workflow.

Episode model inputs summarize standing rules, preferences, guidance, and
memory from the complete sanitized **retained request**, not today's library.
Missing or partial archives do not acquire reconstructed rule matches. The
original source-aware context remains available inline for inspection.

An unwired panel says exactly why it is empty and what would make it work, and
says it about the right thing: once a gap is filled, a panel still tagged "not
recorded yet" reports a fixed problem as an open one and sends someone to plumb
what is already plumbed. An attempt frozen before a change says so about itself
rather than about the product. A panel that looks live and is not is worse than
no panel, and this repository has
already been bitten by that twice today: a deploy that reported success while
old code ran, and a quality watcher that logged "no defects" for a day while
its assessor could not start.

## Conversations

`http://127.0.0.1:4321/conversations` holds direct conversations with the agent,
without Slack. It is an ordinary way to use the same agent: enter here, receive
replies here, inspect the exact execution from each message. The page is a
directory of retained conversations (grouped by recency, times in UTC) beside
the conversation; each row says where the conversation stands and, once any
environment exists, the environment it works in (the one chosen under its
message box, or "No environment"). The index is an empty draft: its composer is bound to a fresh
identity and nothing is written until the first message, after which the browser
opens that conversation; `New` in the directory header returns to the index. A
draft is not a conversation yet: it has no title and no row. Nothing sits
above the messages: the environment is a compact select under the composer,
beside the keyboard hint, saved as it changes with a small Saved beside it,
and with no environment to choose it says so and links to adding one. The
composer sits at the bottom of the conversation column in both, a hint line's
height above the window's edge, so the first message does not move it; the index
shows the ten authored examples in the free space above it, in quiet columns
grouped by what Ryker does (Investigate, Build, Remember), and choosing one fills
the composer without sending. On a phone the composer comes first with the examples under it,
and a bar above the conversation opens the directory as a drawer; there is no bar
on a wider screen. The attachment limits (two files, 8 MiB in total) are said
beside the composer only when a choice breaks them. A file is judged by its
bytes, not the browser's label: any UTF-8 text, such as a log, is read as text,
and a file Ryker cannot read is refused by name, in the composer. A voice message
or video is transcribed before it is sent, and the message shows its transcript
under the file; one longer than 5 minutes is refused with that reason. The empty composer says
"Write a message to Ryker"; Send stays off until there is text or a file; the
browser's own file field is hidden and the composer names the chosen files
beside Attach files. Without a pointer to hover, each example is drawn as a row
to tap. Each message carries a
`View request` link, opening in a new tab, to its own retained execution: an input's
own admission request (or, before it joined a request, its message page, or its
recorded decision when it was ignored) and a reply's producing work turn. While a message
is waiting on admission its progress shows beneath it. There is no runtime rail,
welcome page, start-of-history marker or `/conversations/new` route. Editing an operator message happens
in place: Edit swaps the rendered body for an editor at the same width, Enter
adds a line, Cmd/Ctrl+Enter saves one new revision through the message's own
edit route, Escape cancels without a request, a rejected save keeps the text with
an error beside it, and an open editor survives live patches and reconnects.
While Ryker works, "Ryker is working on a reply" (or, when the work stops, the
failure and its Retry) sits only under the message its current run answers:
the request's active inputs, not every message the request holds. A reply whose
run answered a message that was edited afterwards says "Answered your earlier
wording" in its byline, and an edit refreshes that earlier reply even when it
is not on the latest page.
Reactions sit in one row under each of Ryker's messages, as in Slack: a Work
reply, a quick reply routing sent by itself, or an update Work posted. Compact
pills show each recorded emoji with the count of its current reactors and a
pressed state for the operator's own, then an icon-only "Add reaction" button.
Clicking a pill posts the real add or remove for that exact message, and the
button opens an anchored picker
with the five quick choices and a labelled custom-name field whose validation
stays beside it. A
submitted message is
normalized as a `control_plane` source input and then crosses the ordinary
Inbox, Admission, Episode, Work, state-tool, and Delivery boundaries. The
browser never calls Coop or a model provider directly. Accepted replies and
status are projected from the same PostgreSQL rows that own runtime custody;
there is no second chat transcript or browser-owned recovery state.

A conversation uses the work profile of its environment (the default one when
it starts, or the one chosen for it), exactly as a Slack channel or webhook
source does: that profile pins Ryker's execution settings, digest and repositories. Browser content
cannot select a policy, mount another repository, or widen authority.

One stable UUID identifies the local conversation and its exact destination
thread. Follow-ups can therefore continue the same episode and Coop session,
while a restart simply lets PostgreSQL leases be reclaimed. The page shows only
local operator text and validated attachments, bounded integration-event markers, accepted visible replies and generated images, deliberate
reactions, native host-issued state/task/publication cards and controls, task diff/timeline/evidence/handoff
views over the exact confirmed child episode, and episode lifecycle metadata. A record
or file a reply cites appears as its card or attachment, never as a raw reference. Every control re-reads the exact delivered record and
destination before it mutates state. Integration markers show only the trusted adapter, route, event
type, revision, and custody status; arbitrary payload bodies remain model input and never render.
Prompts, unaccepted candidates, credentials, and state-tool bearer
tokens never render.

This is product-semantic parity, not borrowed platform authority. A direct conversation can exercise the same model,
episode, task, memory, schedule, wait, publication, Emisar, artifact, reaction, source-read, explicit
additional-post, incident, and recovery behavior as a Slack conversation. It publishes the exact five Slack chat
tool names and schemas through a virtual workspace containing only the current conversation. Local
model-requested reactions and host-confirmed extra posts traverse the same durable action outbox and
render in the conversation. Operator feedback reactions are ordered episode events: add/remove updates
the current count without waking work, and a later message carries both current state and bounded event
history into its frozen model context. A reaction on a quick reply or an update is feedback on its
request alone (the message it answered, or the request that posted it), and its pills are read from that
feedback, which names the exact message. Message edits and deletes retain one stable source identity with
monotonic revisions. Search and source reads span the exact conversation across completed episode boundaries, and
uploaded conversation files appear as bounded virtual file resources with the same `files` search and `document`
read contract. An incident offer opens a linked policy-pinned local incident episode in the same timeline,
so the investigation, tools, waits, progress, and controls are real while Slack channel creation is not.
Confirmed tasks automatically start the same trusted readiness checks as Slack when their completed
result contains prepared changes; no second readiness action is needed. Cards retain draft-publication, delivery-check, diff, stop,
close, timeline, evidence, and handoff actions. Local incidents add the same evidence-backed postmortem
view without pretending that a Slack room was provisioned.
The local adapter also keeps an executable allowlist of those five implementations. If the shared Slack
catalog gains or loses a tool without the matching local behavior, the catalog fails closed instead of
advertising a tool the conversation cannot execute.
The adapter reports that it is emulated and has no external effects. Real Slack audience filtering,
workspace content, channel provisioning, membership, topic, pin, and archive effects remain on the
disposable Slack qualification journey because a direct conversation never receives Slack credentials.

The manual qualification journeys that used to live on a Test journeys page
are in [`docs/testing.md`](testing.md#manual-qualification). A journey is
complete only when both the visible platform effect and its durable
Episode/Work/Delivery record agree.

## Technology

The following describes the current implementation.

- **Phoenix LiveView on Bandit**, server-rendered, with live updates over a
  same-origin socket, driven by what the contexts announce after they commit
  (see [Live updates](#live-updates)). No frontend build step, bundler, or
  node_modules. Read models are bounded Ecto projections over the same durable
  stores that own runtime custody.
- **Filters and time windows are links**, not controls. A filtered list is a
  URL, which makes it bookmarkable and pasteable into an incident thread, and
  costs no client-side state to keep in step with the server's.
- **CSS in three hand-written stylesheets** (`ryker-tokens.css`, `control-plane.css`,
  `workspace.css`), vendored. No framework.
- **Same-origin scripts from the `/assets` allowlist only.** Every confirmed
  mutation works without JavaScript. The live shell's modules (`control-plane.js`
  and the `.mjs` files beside it) keep drafts, reading position and the
  conversation controls in the browser; they neither store messages nor call an
  external origin. Charts remain inline SVG with geometry computed server-side.

The test is that the whole dashboard works offline, from the Ryker runtime,
with no assets fetched at runtime.

## Non-goals

- Multi-user, accounts, roles
- Editing prompts or policies through the browser — those are code and config,
  reviewed in git
- Anything that mutates infrastructure; Emisar remains the only path for that
- Replacing the Slack App Home
- Public exposure

## Reviewed memory changes

The Cases page shows how many retained, finished requests Ryker has checked. When a historical finding describes a cause you verified, open the finding and choose **Confirm diagnosis**. The confirmation shows the observations you are endorsing. Ryker can then reuse the diagnosis in its original scope. **Withdraw confirmation** removes that endorsement. If another operator filed the finding on its timeline, restore it to Findings before confirming it.

Signed-in operators can open `/operator/memory/reviews` to apply decisions from a reviewed file. Choose the file and enter its independently recorded SHA-256. Preview checks every eligible finding or learned topic against the installed copy and its current sources. Save the preview before confirming any changes. A finding may move to its original timeline or link to a verified occurrence. A learned topic may move out of future briefings and remain in its history.

Each confirmation checks the same record, revision, evidence and scope again in the transaction that writes its receipt. If a row changes, review it again. Save the receipts to verify the result or undo a decision. Undo also checks the current state. Repeating a confirmed request returns the existing receipt.
