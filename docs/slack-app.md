# Ryker Slack app

Ryker connects to Slack through Socket Mode. Use the steps below to create the app and connect
it to your installation. People can then mention `@Ryker` or send it a direct message.

## Create the app

**Integrations → Slack** in Ryker walks through these steps until Slack is connected, with a link
that opens Slack's **Create New App** with Ryker's manifest filled in and the manifest itself to
copy. The manifest is `priv/slack/app-manifest.yaml`.

1. Create the app from the manifest: follow **Create the app in Slack** on that page, or open
   [Slack app management](https://api.slack.com/apps), choose **Create New App**, create it from a
   manifest and paste the YAML. Pick the workspace, choose **Next**, check the summary Slack
   shows and choose **Create**. Slack validates the manifest before it creates anything.
2. On **Basic Information**, under **App-Level Tokens**, generate a token with the
   `connections:write` scope. It starts with `xapp-`.
3. Open **Install App**, choose **Install to Workspace** and allow it. Copy the **Bot User OAuth
   Token**, which starts with `xoxb-`.
4. On **Basic Information**, upload Ryker's icon as the app icon: the console links it, and it is
   `brand/ryker/avatar.png` in this repository. Slack's manifest has no icon field.
5. Paste both tokens on **Integrations → Slack** and choose **Verify Slack**. Ryker verifies
   them, discovers the workspace, app and bot identities, and stores the tokens encrypted. Do not
   type those IDs yourself.
6. Invite `@Ryker` to the channels where it should work. Ryker detects those invitations and
   starts each channel in the default environment (or none, when no environment is the default);
   choose a channel's environment and participation in the guided setup or on its page in Ryker.

Active full members can use Ryker. To give a single- or multi-channel guest the same access,
open **Integrations → Slack → Allowed guests**, choose the person, and save. The list starts empty.
Remove a person there to revoke the grant. Slack still determines which channels they can join.

Operators are the people who can manage Ryker from Slack: those chosen under **Integrations →
Slack** and, unless that page turns it off, the workspace's admins and owners, as Slack reports
them. Everything below that says "operator" means them (`Ryker.Slack.Operators`).

When updating an existing app, paste the new manifest on the app's **App Manifest** page in Slack;
once Slack is connected, **Integrations → Slack** shows it under **Ryker's Slack app manifest**.
On an app created before 2026-09-13 this
renames the app and bot from `Emisar` to `Ryker`, the slash command from `/responder` to `/ryker`
and the message shortcut callback to `ryker_investigate_message`; upload Ryker's icon
(`brand/ryker/avatar.png`) again under **Basic Information**. Cards posted
before that release keep their old control ids, and Ryker acknowledges a click on one and does
nothing else; a shortcut invoked under its old callback, before the manifest is applied, is
acknowledged the same way.
Reinstall when Slack reports that the updated manifest adds an OAuth scope. The Agent experience
adds `assistant:write` and `im:history`, while per-user Home visibility adds `im:read` and
`mpim:read`. For group DMs Ryker belongs to, add the `message.mpim` bot event under **Event
Subscriptions**. It uses the existing `mpim:history` scope and lets Ryker consider human messages
without an `@Ryker` mention. Explicit conversation settings and observe-only mode still apply.
Conversational channel setup uses
bounded `conversations.list` membership reconciliation and `usergroups:read` to validate and expand
explicitly selected incident audiences. Lightweight acknowledgements use `reactions:write`;
`reactions:read` plus the `reaction_added` and `reaction_removed` events let Ryker understand
feedback on its own messages in later conversation turns. Reaction events never start work or
authorize an action by themselves.
Custom emoji discovery uses `emoji:read` to cache the workspace's emoji names and aliases.
After adding this scope, reinstall the app to enable discovery. Without it, standard reactions
and the other Slack capabilities continue to work; Ryker does not guess custom emoji names.
Channel-resource discovery uses `bookmarks:read` to list the configured channel's bookmarks before
reading an exact authorized Slack file or canvas. Existing installations must be reinstalled after
adding this scope; otherwise Slack returns `missing_scope` and the bookmark capability remains
unavailable.
Screenshot and document analysis uses `files:read`. Generated image and chart delivery uses
`files:write` and Slack's external upload flow. After adding either scope, reinstall the app before
rerunning the guided Slack acceptance journeys. The command, message shortcut, interactive controls, and
subscribed events are delivered over Socket Mode and do not need a public request URL. The shipped
manifest uses Slack's current `agent_view`; applying it to an older `assistant_view` app performs
Slack's irreversible Messages-tab migration.

Each Slack message may include up to two bounded Slack-hosted files. Ryker supports PNG,
JPEG, WebP, and GIF screenshots; UTF-8 text, Markdown, CSV, JSON, and YAML; and PDF documents.
The combined files in one message are capped at 8 MiB. The ordered worker downloads a private Slack
URL with the bot token, verifies the Slack host, declared type, detected content, size, and SHA-256
digest, and submits a typed read-only artifact to Coop. Private URLs and bytes never enter model
prompts, Slack output, compact summaries, or long-term memory. Ryker retains only bounded
Slack metadata under normal operational-data retention; Coop removes the binary payload when the
turn becomes terminal. Unsupported or misleading content fails closed with a user-visible retry
message and does not start repository work.

Voice messages and videos (m4a/mp4/aac, webm/ogg/opus, mp3, wav, flac, mov) are kept too and reach the
models as words. Ryker uses Slack's own transcript when Slack finished one; otherwise Ryker
transcribes the recording itself, with whisper large-v3-turbo, which Compose runs beside it, or
large-v3 on a Mac's GPU when `scripts/voice-service.sh` runs it (see Voice messages in
[operations](operations.md)), else in its container with ffmpeg and whisper.cpp's multilingual
base model shipped in the image, so a voice message is handled like typed text. The gateway downloads and keeps
the recording, records the message with its transcript pending and acknowledges the envelope at
once; a transcription worker then transcribes one recording at a time and fills in the words, and
routing waits for them before it decides. A transcript not ready three minutes after the message
arrived is not waited for: routing reads that Ryker could not transcribe it. So a long clip is never
delivered twice and no other Slack event waits behind a transcription. A recording is bounded at 5
minutes and 8 MiB, and gets 90 seconds whichever model reads it. One past those bounds, or one Ryker
could not transcribe, reaches routing saying so in plain words, so Ryker can ask for text instead of
ignoring it. Each transcript is kept beside its recording, so the same Slack file is never
transcribed twice. The recording's bytes never go to Coop; its transcript does, inside the message.
To read voice with a larger model, point `RYKER_WHISPER_URL` at a whisper.cpp server
("Voice messages" in [`operations.md`](operations.md)); `RYKER_WHISPER_MODEL` swaps the bundled
model file only where Ryker runs outside Compose.

For a requested data chart, `render_chart` draws line, bar, histogram, heatmap, and scatter charts
locally with Vega-Lite, Ryker's palette and bundled IBM Plex fonts. It takes inline observations
and labelled axes with units, then returns an attachment reference immediately. The controller
renders it, so workers need no chart packages, and no observations go to an external chart service.
The reply summarizes the result and cites the underlying observations; Slack also uses that reply
as the image's accessible description. The tool is available for live Slack and console replies.

When a user explicitly asks for another image or diagram, the agent may create up to five PNG, JPEG, WebP,
or GIF outputs in Coop's per-turn output directory or return typed ACP image content. Coop stores
the bytes outside the text transcript and exposes content-addressed metadata only after the turn is
terminal. Ryker accepts only visuals explicitly referenced by that turn's strict response,
verifies type, size, and SHA-256, requires a title and useful alt text, and uploads each file to the
same channel and thread as the prose reply. The durable filename includes the delivery ID so a lost
Slack response can be reconciled without a duplicate upload. Slack shares an upload a moment after it
completes, so an attempt that has not seen the share yet leaves the uploaded files' IDs with the reply,
and the next attempt waits for that share instead of uploading the images again. Images are
presentation artifacts; charts do not become evidence unless their underlying observations are
separately sourced. A reply may combine local charts and worker images, up to five attachments
and 8 MiB total. Repeating the same chart request in one turn reuses its existing reference.

The Docker image includes the checksum-pinned native `vl-convert` renderer. For development,
`make chart-check` installs it under `_build/charts/<OS>-<architecture>` and runs its offline rendering checks;
set `RYKER_CHART_RENDERER` to that directory's absolute `vl-convert` path when running Ryker
outside Docker. Each chart accepts at most 500 observations, six series and 24 categories per
axis, and rendering stops after 15 seconds. The controller renders one chart at a time;
parallel calls receive a retryable busy result. It accepts values and labels, never raw Vega
expressions, data URLs or file paths. Ryker checks the specification for URL fields and restricts the converter’s network access.

Slack displays only the manifest's static slash-command usage hint; it does not ask the app for
dynamic subcommand completions. Keep the hint short, and keep it to verbs that exist. The hint names
the emergency kit — `status`, `sign-in`, `proactive`, `shadow`, `assignments` and `help` — and the
full guide comes from `/ryker` or `/ryker help`. `sign-in` replies, privately, with a link that
signs an operator in to Ryker's console once in the next 15 minutes; anyone else is told to ask for
an invite (operations.md, "Signing in"). App Home's **Open the console** button does the same with
a link made each time Home is drawn. `assignments` lists a channel's standing rules and pauses,
resumes or deletes one. Creating one is a conversation: the model's `propose_automation` offer and its
confirmation card, not a verb. Anything else the command used to do is now on App Home, on a pinned
card's buttons, in the web control plane, or in the saved Slack connection; a retired verb answers
"Unknown `/ryker` subcommand" followed by the guide.

Inviting `@Ryker` to a channel saves safe defaults at once, and its welcome offers **Be proactive**
or **Mentions only** plus a **Customize** path. Customize starts a four-question setup conversation. A configured operator chooses
mention-only, proactive, or shadow participation; the channel's environment, or No environment,
which answers without any repos or Emisar and is never the default; app-alert escalation; and the
incident audience. Answers may be replies in the setup thread or top-level messages from
the setup initiator while the 30-minute session is active. The final card shows the normalized
typed configuration and safety boundary. No setting changes until the operator who started the
setup selects **Save settings**. Slack user mentions are membership-checked, user groups are resolved through
Slack, and action payloads contain only the stored setup ID.

The conversational surface is primary. Operators ask in their own words; the model classifies the
intent and the host executes it deterministically. There is no phrase table — a plain channel
message is never a command, whichever words are in it. `@Ryker reconfigure this channel` is the
one request still read from text, because channel setup has to work when the model is unavailable,
and it is read only when Ryker is addressed. The slash command remains a recovery surface
rather than a second configuration system.

The icon is the supplied 512 by 512 Ryker avatar (`brand/ryker/avatar.png`, full crop, graphite
background). Its SHA-256 checksum is:

```text
bc877b38a76c56d8a20c4a6ea9d39b2b984bd0c8bcc87d6eeb3c505d80e6a7c4
```

Do not add additional scopes, event subscriptions, commands, shortcuts, App Home tabs, or Slack
agent surfaces speculatively. Slack reviews must be able to exercise every requested capability,
and the manifest tests plus guided live journeys treat its scope list as the runtime contract.

The `message.channels` and `message.groups` subscriptions let Ryker participate throughout a
created incident room and triage configured operational feeds. Anyone in an incident room can talk
to Ryker there without mentioning the bot; an app's posts in the room are not heard. Human messages in effectively proactive channels are
classified as ignore or a reply that follows the human's channel or thread location; a reply can
offer an operator-confirmed incident without creating it. A credible unresolved external-app alert
can create an incident room directly where the channel's alert setting says so; an explicit human
incident request gets the offer. The installation participation default
decides channels that never chose for themselves; `/ryker proactive` saves an explicit choice
for one channel, or moves the installation default when it is given `global`. Current-state questions can use policy-authorized read-only
Emisar investigation before that decision. Slack can send both `app_mention` and a channel
message for one mention. Ryker records the first copy once. That mention lets other members
follow up in its thread even when the channel uses mentions only.

Operators can ask Ryker to remember only typed behavior. A supported preference changes
investigation depth, response detail or where Ryker replies; a supported standing rule is a
source-event automation that watches one source (Slack, GitHub or a webhook) for events matching an
exact filter and does read-only work on them. Ryker first renders
the normalized behavior, scope, expiry, source filter, and safety boundary for confirmation.
App Home and the web control plane provide state-aware management. Matching rules can
operate when broad proactive triage is off, but never create an incident or authorize a mutation.
A match asks the model to evaluate the event instead of forcing a reply: it can ignore intermediate
or duplicate lifecycle events, react when sufficient, or reply in the source thread when useful.
Terraform review requires exact plan evidence from the message or a read-only tool rather than an
inferred repository diff.

The Messages tab is an Agent surface whose suggested prompts come from the app manifest, plus
native progress indicators.
Direct messages are always read, even when normal-channel proactive mode is off, and go through
the same admission as any other message. The **Investigate message** shortcut does the same for one selected message.
App Home summarizes current incidents, active sessions, failed durable work, current channel
situations, and the commitments Ryker owes the team; the web control plane shows the same records
with more history.

Open a request by its title to return to its exact Slack location. Blocked work shows what stopped
Ryker and what to do next, separately from the request's title or the health of the system it names.
Alert titles can come from Slack attachments or rich text. When neither a title nor source text is
available, Home shows when the request began.

Memory and behavior rows link to their source while the exact user still shares it. Configured
operators can use state-specific memory, schedule, publication-recovery, and safe retained-work
controls. Home excludes Slack Connect and private or direct conversations the operator no longer
shares with the bot. These surfaces do not weaken operator authorization or incident-creation rules.

An explicit repository-change request from a workspace member or approved guest starts an engineering task
without another confirmation. Suggestions nobody requested still offer **Start task**. Work stays in the source Slack
thread and creates an isolated writable Coop fork; the rest of the shared channel remains read-only.
Members and approved guests can collaborate there, edit, test, and commit repository files under Coop
contributor policy and review the changes. The task runs in its conversation's environment, under
that environment's contributor policy, and must name one of the environment's repositories; a
conversation with no environment has none a task could change. The environment supplies the task's
configured tools, including its Emisar account. Publishing requires **Let Ryker open pull requests**;
when enabled, Ryker opens a draft from the exact reviewed candidate without a further click. Stopping or
closing the task and discarding retained work stay operator decisions. The task cannot merge,
deploy, sign, or mutate infrastructure. Replies in that thread continue the same task without an
`@mention`.

The public and private channel archive, unarchive, and deletion subscriptions keep incident-room
lifecycle state durable. Ryker pauses an open incident when its room is archived, preserves the
channel identity, Coop session, fork, and audit history, and stops attempting Slack delivery.
Unarchiving restores the room. Slack deletes a channel for good, so a deleted room's investigation
is closed the way **Close request** closes it (a run still working stops first, on its worker's
answer), one fixed note goes to the alert thread the room was opened from (*The incident room
#name was deleted. Reply here to pick it up.*), and the room is closed with that reason, which
frees its place in the open-room limit and keeps its history. A reply the investigation finished
but had not yet posted in the room is posted, unchanged, in that alert thread ahead of the note;
one Slack refuses there for good stays owed on the Failures page for a retry, and the room still
closes; once that retry posts it, the investigation closes as well. A periodic `conversations.info` check repairs missed archive events; `channel_not_found`
is recorded as unavailable rather than treated as proof of deletion.

## Production profile

The current app is production-ready for a dedicated, single-workspace deployment or a controlled
unlisted pilot. Its public support facts are:

| Field | Value |
| --- | --- |
| App name | Ryker |
| Bot display name | Ryker |
| Short description | AI teammate for alerts, code, and on-call work |
| Support | https://emisar.dev/support |
| Support email | support@emisar.dev |
| Privacy policy | https://emisar.dev/privacy |
| Security | https://emisar.dev/security |
| Pricing | https://emisar.dev/pricing |
| Language | English |

Keep Slack tokens in Ryker's encrypted credential custody, never in the manifest, environment, or repository. Add at
least one Slack app collaborator, use a separate development app and workspace, and exercise
installation, mention replies, explicit incident requests, incident-offer controls, restart
recovery, and uninstallation before a production rollout.

## Marketplace boundary

The current app must not be submitted to the public Slack Marketplace. Slack does not accept
Socket Mode apps in the Marketplace and requires HTTP request URLs for published apps. Ryker
also intentionally has one configured workspace and static operator-managed tokens; it does not
yet implement a public OAuth installation and onboarding lifecycle.

Complete these items before adding an `app_directory` section to the manifest:

1. Add HTTPS endpoints for Events API and interactive payloads, including Slack signing-secret
   verification, timestamp replay protection, fast acknowledgement, durable processing, and
   idempotency. Disable Socket Mode after production HTTP delivery is proven.
2. Add OAuth v2 installation with `state` verification, per-workspace encrypted token storage,
   installation updates, revocation and uninstall handling, and a multi-workspace tenancy model.
3. Publish a Ryker-specific installation landing page and post-install onboarding path. The
   existing Emisar home page is not a substitute for an app installation page.
4. Add the manifest `app_directory` fields only when their landing, privacy, support, language,
   pricing, and optional direct-install URLs are live and accurate.
5. Prepare production Slack screenshots at 1600 by 1000 pixels, scope-by-scope justifications,
   AI model and data-retention disclosures, reviewer instructions, and external-workspace install
   evidence required by Slack.

References:

- [Slack app manifest reference](https://docs.slack.dev/reference/app-manifest/)
- [Slack Socket Mode requirements](https://docs.slack.dev/apis/events-api/using-socket-mode/)
- [Slack HTTP and Socket Mode comparison](https://docs.slack.dev/apis/events-api/comparing-http-socket-mode/)
- [Slack Marketplace guidelines](https://docs.slack.dev/slack-marketplace/slack-marketplace-app-guidelines-and-requirements/)
