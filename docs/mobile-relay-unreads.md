# Relay unreads on mobile

Proposed final rollout step for iOS and Android. A read on desktop should clear
the same item on the phone, even when the phone missed the message. Reading on
the phone must still work offline. See the [mobile vision](../VISION_MOBILE.md)
and [activity contract](https://github.com/block/buzz/blob/main/docs/buzz-v1-activity.md).

## When to switch

Keep `BUZZ_V1_ACTIVITY` off by default. The first enabled release carries
existing unreads and sends marks while retaining local display. Only ship
the display change in a later release, after desktop has switched. The first
release still derives unread indicators from local messages and read markers.

Before enabling ordinary marks, including automatic reads, load and decrypt
NIP-RS or confirm it is absent. Carry every conversation and listed thread
shown unread, including persisted Activity overrides that still reopen a
listed row. A missing marker alone is insufficient.
Carry the thread itself even when its parent is highlighted. Wait for a known
outcome for each transfer and save completion before releasing queued marks.
The first ordinary mark on any device closes carryover for the entire account.
Only unread flags transfer. A chat read on this phone before it began
sending marks can appear unread at cutover if the relay still has it unread.
Old mention counts and divider positions do not transfer.
Legacy per-message flags live only in memory. There is no durable message
history to import from those flags. The first writer release must capture
new Mark unread actions, including Activity overrides. For a message, queue
`mark_unread` with its ID and its timeline or thread target.

Choose one source for all surfaces per community origin and signed-in key.
Keep local display through carryover and until a complete post-carryover
activity list is available. A successful read alone cannot prove completeness.
Stage at most 20 pages of up to 500 rows each. Require a terminal cursor
and catch up from page one's marker even on uninterrupted fills. Publish
the switch together with the caught-up snapshot. A reset discards the staged
pages. A remaining cursor at the cap or an eviction means incomplete coverage.
Before cutover stay local. After cutover keep the last good view, indicate
incomplete sync and leave missing rows unknown. Do not loop on the page cap.
Store transfer completion, whether display has switched, pending actions
and rollback choices outside the disposable snapshot cache, keyed by origin
and signer. Never repeat carryover to rebuild a cache.

In the first enabled release, import mutes once under the [compatibility rules](https://github.com/block/buzz/blob/main/docs/buzz-v1-activity.md#compatibility).
As soon as import completes, stop writing mutes to synced preferences.
Use relay `state` plus pending `set_state` edits for mute settings then,
including when filtering local unreads. A mute changed on desktop can
therefore affect phone highlights before read positions switch. Keep a
device-only copy for offline and rollback display. Follow the contract's dated follow rules, including the DM exception.

## What people see

Use shared selectors over the [activity store](../lib/shared/relay/buzz_v1/activity_store.dart)
with pending actions applied in order. Keep verified local messages for text,
authors and navigation. A missing preview must not hide an unread target.
Build one shared index per published batch off the UI isolate. Each visible
row selects only its own value. Keep unchanged rows stable.

| Surface | Rule |
| --- | --- |
| Messages, DMs and Solo | Use the matching conversation's unread flag. Show attention for an unread participating or followed thread under its parent without advancing the parent's read position. A broadcast can affect both rows. |
| Unreads filter and Next Unread | Use the same visible attention as the list, visiting a parent once even with several unread threads. Preserve ordering and expose the threads that explain the highlight. |
| Activity and its bell | Preserve [Summary groups](../lib/features/home/attention.dart) as separate [Activity rows](../lib/features/activity/activity_page.dart), including relay-only targets. Group only uncovered events by the existing inbox key. Keep local Done, reminders and drafts. The bell follows the remaining unread groups. |
| Mentions | Match by event ID. A mention can still get through a mute. Fetch the separate mentions feed on open and page on demand, following even empty pages with a cursor. |
| Badges | Count eligible conversation and thread rows after local changes. Use the relay mention total (capped at 99) only while current. Count eligible Summary groups once for the app icon. Never add overlapping totals. Exclude archived channels and hidden DMs from badges. |

Within a DM, keep top-level messages and each unread thread root separate.
Two unread roots have two destinations in Summary and Activity once groups
are available. A covered event never contributes twice. Two mentions in muted
threads can contribute one or two groups even with identical totals. Only
count them with evidence of their destinations and current unread state.
With incomplete evidence, remove the stale icon number. Show a dot for known
attention where supported, otherwise no badge, even if that lasts until
Mentions opens. Never download history just to compute the icon number.

Locate unread mentions by joining relay evidence to cached mention rows or
verified events, including the [existing 50-event addressed query](../lib/features/activity/activity_provider.dart)
on reconnect. Highlight the destination and include it in Activity even
through a mute, without changing the muted row's own unread flag. A total
or an unmatched ID cannot identify a destination. The ID list includes
archived channels and hidden DMs, so an unmatched ID alone cannot establish
badge eligibility. Never count IDs as a substitute for the mention total.

When only the unread mention ID is known, show an unread entry in Activity
that opens Mentions. Keep the bell lit for eligible unread attention even
when the icon has no number. Leave specific channels unchanged until normal
sync or opening Mentions identifies the destination. Then replace the entry
with its group, merging duplicates. Remove it if the mention is read first.

If held mentions lack coverage after startup or reconnect and the ordinary
delta returned `unread_mentions: null`, issue at most one shared `since` with `kinds=thread`
from the current list marker for that sync. This [requests mention coverage](https://github.com/block/buzz/blob/main/docs/buzz-v1-activity.md#staying-current)
even on an idle relay supporting the field. Use only the coverage. Never
advance the main marker or replace the unfiltered delta with this response.
Honor reset through the normal refill path. An empty ID list still carries
a cutoff. An absent field on an older relay leaves coverage unknown.

Follow the [client rules](https://github.com/block/buzz/blob/main/docs/buzz-v1-activity.md#what-a-client-does)
for feed paging and refresh. Never fetch individual unknown IDs. Only refresh
an open unread-only feed for missing IDs under the contract's cursor and order
conditions. Refresh an open feed from page one on reset, reconnect or join,
and on deltas carrying totals when older v2 relays omit `unread_mentions`.

Apply [mention coverage](https://github.com/block/buzz/blob/main/docs/buzz-v1-activity.md#staying-current)
only to mentions held at request start. Omission means read only strictly
after the cutoff. Preserve later arrivals, marks pending at request start
even if since acknowledged, and all newer marks.

A late Mentions page must also respect newer coverage. If coverage changed
while a page was in flight, discard that response including its cursor.
Keep the current rows and retry the page from the same cursor while still
needed, coalescing retries. Discard outstanding pages when the feed restarts.
This also protects mentions the phone had never loaded.

## Reading and recovery

- Apply the contract's live rules to verified subscription events once per
  flush. Incoming messages send no signal. Update conversations, threads,
  broadcasts and mentions immediately, respecting mutes and agents-only
  exclusions. An ordinary send here updates the preview but preserves a
  manual unread flag or rewind and its read position. Otherwise it reads
  the row. For own posts from elsewhere preserve unread and coalesce the
  prescribed delayed delta.
- Apply a queued mark immediately and retain it outside the disposable cache.
  Update highlights, groups and counts together, including known mentions
  through the anchor in that scope. Withhold uncertain numbers offline.
  Send it after carryover. Retry an uncertain write with the original operands
  before later marks in that scope. A message unread rewinds from that message
  in its timeline or thread. Respect the account floor and any earlier unread.
  Capture the divider on entry before marking read. Use `unread_from` or
  `read_through` per the contract, including its missing-anchor rule.
- Reuse returned rows only for an uncontested write. A missing row response
  never cancels an applied outcome. After writes settle, run one unfiltered
  `since` through the shared sync loop for a mention badge or open feed,
  even with returned rows or a signal. Share that read with recovery for
  missing rows or overlapping writes. A read started before the write
  completed cannot satisfy it.
  Discard older list responses, including their markers and totals, when a
  write was acknowledged since request start. Keep its effect after dequeue
  until a read started after acknowledgement reconciles it. Preserve newer
  pending actions. Surface rejections and restore confirmed state. Never
  resurrect a remotely cleared unread from a legacy local flag.
- Cold launch shows the last complete scoped snapshot and pending actions
  before waiting for discovery, once local access and identity are established.
  Gate requests on discovery. Use the shared sync loop for signals and
  catch-up. Drop dependent threads and mentions on removal. Ignore late
  responses after account or community changes.
- Offline or on transient failure, keep the last good view with stale status
  and retry. Without a usable snapshot after cutover, keep conversations
  accessible and show loading or an error with retry, never an all-read screen.
- A relay that never offered version 2 keeps the existing local experience.
  After cutover, successful discovery without compatible v2 support stops
  activity requests. Keep the last view stale across rows, filters and bell,
  withhold counts and retain queued actions. Recheck on reconnect and resume.
  A 401 or 403 is an access error. Hide restricted data, show the error and
  pause network retries until access is restored. Never infer a local switch
  or an empty inbox. Continue recording authorized local actions during
  outages under the writer's automatic limit. Preserve explicit edits and
  retries. Surface storage failures without claiming the edit synced.
- For a display regression revert to the local-display release with sync
  still enabled. For a full stop ship with the switch off and use the
  existing local read path everywhere. Keep saving local actions throughout
  rollout. Remote-only changes may differ on rollback because the two stores
  do not synchronize. From the moment a transfer plan is saved, even before
  the first batch finishes, keep appending reads, unreads, mute and follow
  changes to the durable queue while transport is off. On re-enable finish
  any interrupted plan before replaying those actions in order. An offline
  unread followed by a read during rollback ends read.
  Undated marks apply in relay arrival order. Replay can supersede an edit
  made on another device while this phone was offline.
  Never start a transfer for a new account while disabled.

## Experimental notification replies

After an accepted [notification reply](adr/0004-notification-reply.md),
durably queue a read through the notified message in its timeline or thread,
even without a window. Never wait for carryover or an activity POST to finish
the reply. Keep existing notification removal rules. A relay unread flag
alone cannot identify which delivered notifications a remote read covered.

With sync enabled, replying to notification A after B arrives in the same
thread or Solo chat can mark B read on every device, even if the phone
never received B. [Posting the reply advances the sender's read position](https://github.com/block/buzz/blob/789aeed5901dec348b18ddcbde8700de347ba0bf/docs/buzz-v1-activity.md#L702-L706)
unless a manual unread protects it. The separate `mark_through` A cannot
undo that advance and can itself clear a manual unread in A's scope.
Do not guess where to rewind. That could undo a desktop read. We accept
this limitation for rollout because notification replies are experimental.

## Verification

Use deterministic fake-relay journeys. Start a delta, receive a mention,
acknowledge and dequeue a read, then deliver the old delta. Both the mention
and the read must survive before refresh finishes. Exercise interrupted fills,
the page cap, cache deletion, identity changes, refusal and support restoration.
Queue a read before rollback and mark unread while disabled. Verify the newer
unread survives re-enable, then repeat in reverse order.
Repeat with mute then unmute. Pause transfer with an unread channel in
the saved plan. Read it during rollback and verify it stays read after replay.
Return an old first page after a desktop read cleared a mention via a delta.
Verify the mention stays read. Post to a manually reopened thread and check
its unread flag and position survive.
Check a live DM without a signal, a missed
muted mention with Mentions closed, and a write returning rows but no totals.
Return an unread ID outside the addressed query with a positive mention
total. Verify the bell and Activity link work without guessing a channel or
fetching the event. Open Mentions and verify the muted channel lights up
and the mention appears once. Repeat with a remote read before discovery.
Open one of two unread threads in the same DM. The other must remain
reachable in Activity and Summary and count once on the icon.

For a live smoke test, carry a DM, a thread with a nonbroadcast reply and a
manually reopened thread. Verify both thread flags survive an unrelated DM
read. Read the original DM on desktop while the phone is offline. Mark a
reply unread on the phone and restart offline. Reconnect, verify the DM
clears and the thread remains reachable, then read it on desktop and check
the phone clears the matching indicators.
