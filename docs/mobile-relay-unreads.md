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
listed row. Marks saved before per-account Activity state are not transferred
because their account is unknown. A missing marker alone is insufficient.
While the one-time transfer is open, carry a listed unread thread and
its highlighted parent channel. A followed reply alone can put a dot on the channel.
A full page of quiet replies can also leave a backlog hint because the
page may hide an older unread post.
Both can carry the channel even when its timeline is read. This needs no
queued read. It preserves the channel flag when a reply page hides an
older mention without downloading more pages to distinguish the two cases.

Wait for the first Activity result. If a replacement is loading and the
held result is incomplete or omitted current DMs, give it up to eight
seconds from the first such check. Further reloads share that deadline.
If a replacement source fails, carryover keeps its eligible held rows
for the same account and community. Exclude ordinary messages from DMs
the person left. This does not change the rows shown in Inbox.
Carryover uses the rows Activity holds when the reload finishes or the
time limit expires. A late reply can miss that cutoff.

Carrying over a mention you marked unread is best effort. The phone
needs the row as well as your saved choice. It can miss the row if:

- A reload finishes before carryover first checks Activity and the
  request for mentions failed.
- One reload finds the mention but the next fails to load it before
  carryover checks again.
- The app spends the rest of the eight-second wait in the background
  and carryover resumes before the mention loads.
- Newer mentions push it off the loaded page.
- The app restarts before saving the carryover plan and loses the
  in-memory row without loading it again in time.
- Reconnecting and loading the mention takes longer than the wait.
- The phone saw the mention only in a channel and no longer has that
  observation when carryover checks Activity.

If the mention shows as read after carryover, mark it unread again.

Wait for a known outcome for each unread transfer
and save completion before releasing queued marks.
The first ordinary mark on any device closes carryover for the entire account.
Only unread flags transfer. A chat read on this phone before it began
sending marks can appear unread at cutover if the relay still has it unread.
Old mention counts and divider positions do not transfer.

On first sync, if the phone saves a channel or thread as unread in its
transfer plan, it drops earlier queued reads through a message in that
same channel timeline or thread. This includes reads after upgrade but
before the plan is saved. It protects newer unread messages, even though
the relay may already have finished the transfer on another device.
A mention you read in that window can count in Mentions again, even in a
muted channel. If you marked a chat unread and then read it in that window,
the earlier Mark Unread can replay alone and reopen the chat even after
desktop read it. This flag does not rewind to an older message. Reading
to the bottom on the same phone may send nothing if its local position
already covers the last post and it has no local unread flag. The phone
can look read while a device displaying relay state shows the channel
unread. Both carried and replayed flags last until the relay receives a
`mark_through` for that timeline. A desktop sending relay reads can send
one when the reader stays at the bottom. On the phone, reading a newer
top-level post to the bottom or choosing Mark Unread then Mark Read with
a valid timeline message can send one. Simply reopening an ordinary
channel on the phone or reading a nonbroadcast thread reply alone does
not clear the parent channel. These limits also apply when a thread dot or
backlog hint causes the phone to discard an earlier queued channel read.

Carryover starts one eight-second timer the first time it needs a thread
author while the app is in the foreground and unread history is complete
for the current follows. All pending lookups share it. Retries and
returning to the app do not restart it. Time in the background counts
while the device’s timer advances. On Android, deep sleep pauses the timer.

Once the timer expires, carryover uses what the phone knows when the
other checks pass. If the phone still needs the author to establish
interest, it skips that thread’s unread flag. If history becomes incomplete
again after the timer starts, a thread found after expiry gets no wait and
is skipped if it still needs the author lookup. Replies also sent to the
channel already count there and do not trigger this wait, so their
threads can still be missed.

After a channel is unmuted, the timer can expire while a thread’s author
is still unknown, and carryover then starts reading the channel’s missing
history. If learning who started the thread makes that read unnecessary,
the phone can still send it. Recovery can request up to two batches per
pass and retry later. Queued read and unread marks wait until carryover
finishes.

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
On mobile, wait for `buzz-v1-carry-state` before importing a mute. Never
send an import as an explicit edit. Recheck support on every connection.
Rebuild unsent batches from current preferences. Resolve a possibly sent
batch with the same protected operands, then reconcile any later changes.
An explicit choice on another device wins if the relay saved its timestamp.

When the relay advertises protected imports, settle mutes before taking
the unread snapshot. If a request hangs or repeatedly fails, unreads wait.
An unmute during that import can therefore reveal an old unread in time
for the snapshot. Once mutes have settled and the phone has saved its
unread plan, losing access to the mute list cannot hold up that plan.

If Activity is available without protected imports, send visible unreads
once as soon as the evidence is ready. Save unread completion separately
and release queued edits. After a restart, resume from the saved plan.
When a later connection advertises protected imports, reconcile current
mutes without scanning unread history again. Until then another device
can show the channel as unmuted. If you unmute during
that gap, an old unread hidden at the snapshot can be missing on desktop.

Recheck support immediately on reconnect for unfinished transfers. After
a negative Activity answer, offline reads stay local. On reconnect the
phone queues marks while discovery is in progress.

**Known delay on any relay with sync.** If you tap Mute or Unmute while
the phone rechecks support after a disconnect, the writer can mistake a
saved tap waiting for that answer for a failed save. Queued mutes, reads
and Mark Unread actions for that account on that relay can reach other
devices late, even in other chats. The first retry waits 1 to 2 seconds.
Repeated failures can raise the wait to 5 minutes per attempt. The phone
retries automatically when ready. The delay itself loses no edits.

**Before public builds enable sync**, fix these limits:

- **Marks can stop reaching other devices.** If the phone first syncs
  with a relay that offers sync without protected imports, a later
  connection can advertise protection while the delayed mute import
  keeps failing. Mark Read and Mark Unread stay saved on the phone but
  wait for a definite import result while protection remains advertised.
  This can last indefinitely. Restarting the app retries the same work.
- **A channel can go quiet again.** If the phone first syncs with a relay
  that offers sync without protected imports, you might unmute a channel
  on another device before the delayed import. If the relay saved that
  Unmute without a timestamp and the signed mute list still says muted,
  the delayed import can mute the channel again. On a relay that offers
  sync without protected imports, once the phone saves unread completion,
  taps made while the mute list is unreadable go out before the delayed
  import. The same risk applies to those Unmute taps.
- **An unreadable signed mute record can leave an old list in use.**
  After a restart or relay rollback, an older or empty answer can look
  current. A later tap can republish the old list as new. A channel can
  go quiet again after an unmute, dots can come back after a mute, or
  an unread hidden by the stale mute may never carry over. The phone must
  remember the newest verified revision for each identity and relay across
  restarts. Pause publication and first transfer until that revision or a
  newer one is readable, even if a relay rollback leaves them paused
  indefinitely.

Keep previously queued edits. For every account, even with a saved plan,
discard mute taps pending a support check when it conclusively reports no
Activity support. If the app stops after that answer but before the
deletion is saved, and the next conclusive answer is positive, all mute taps
still pending in that window will be sent. This is an accepted limit.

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
  Send it after carryover unless the first-sync exception above applies.
  Retry an uncertain write with the original operands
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
  or an empty inbox. Continue recording authorized local actions while
  offline or retrying transient failures under the writer's automatic limit.
  Preserve explicit edits and retries. Surface storage failures without
  claiming the edit synced.
- For a display regression revert to the local-display release with sync
  still enabled. For a full stop ship with the switch off and use the
  existing local read path everywhere. Never start a transfer for a new
  account while disabled.
- **Known rollback limit.** Even after the phone saves a transfer plan,
  a build with `BUZZ_V1_ACTIVITY` off or a relay that confirms it no longer
  supports Activity can leave new reads, unreads and mute changes local to
  the existing phone experience. They do not enter the Activity queue.
  Dated follows keep their separate storage and reconciliation rules.
  When sync returns, finish any interrupted plan before replaying saved
  actions. A queued read can clear a later local unread on desktop, or an
  earlier mute can override a local unmute. The phone and desktop can
  disagree until the person repeats the action with sync available.
  While the phone still uses local read markers, reopening a regular
  channel you read during rollback may send nothing. The phone already
  shows it as read. Once sync returns and Activity shows the latest
  message, choose **Mark Unread** in the channel menu, then reopen the
  menu and choose **Mark Read**. Reading a newer message also works.
  Undated marks apply in relay arrival order. Replay can supersede an edit
  made on another device while this phone was offline.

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
Queue a read, disable the build switch and mark the same chat unread.
Check the phone shows unread locally. Restore sync and verify the older
read can clear the relay flag. Repeat the unread with sync available and
verify it reaches the relay. Repeat with confirmed loss of support and
with mute then unmute. Contrast a transient network failure, where the
phone keeps queuing authorized actions. Check that an interrupted saved
plan finishes before replay.

Use a regular channel for this check. A DM, Solo chat or forum can sync
the read on reopen. After carryover, turn the switch off and read the
unread channel on the phone.
Restore sync with local display still active and no new messages. Check
that reopening the channel leaves it unread on the relay. With the latest
message in the Activity preview, choose **Mark Unread**, then **Mark Read**.
Verify the relay clears the unread flag and advances through that message.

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
