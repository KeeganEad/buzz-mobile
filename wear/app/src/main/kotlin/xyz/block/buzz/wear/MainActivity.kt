package xyz.block.buzz.wear

import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.launch
import android.content.SharedPreferences
import android.os.Bundle
import android.app.RemoteInput
import androidx.wear.input.RemoteInputIntentHelper
import androidx.activity.result.contract.ActivityResultContracts
import android.os.Handler
import android.os.Looper
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.wear.compose.foundation.SwipeToDismissKeys
import androidx.wear.compose.foundation.pager.PagerState
import androidx.wear.compose.foundation.pager.rememberPagerState
import androidx.wear.compose.material3.SwipeToDismissBox
import org.json.JSONArray
import org.json.JSONObject
import xyz.block.buzz.wear.core.Attachment
import xyz.block.buzz.wear.core.MediaFetcher
import xyz.block.buzz.wear.core.MessageTarget
import xyz.block.buzz.wear.core.QuickReactions
import xyz.block.buzz.wear.core.recentDmIds
import xyz.block.buzz.wear.core.NostrEvent
import xyz.block.buzz.wear.core.attachments
import xyz.block.buzz.wear.core.RelayConnection
import xyz.block.buzz.wear.core.WatchKey
import java.util.concurrent.Executors

internal data class Line(val target: MessageTarget, val mine: Boolean, val text: String, val media: List<Attachment> = emptyList())

/** Something to pick from a list: a community, a channel or an agent. */
internal data class Choice(val id: String, val name: String, val picture: String? = null, val icon: BuzzIcon = BuzzIcon.Channel, val directPeer: String? = null, val isAgent: Boolean = false)

class MainActivity : ComponentActivity() {
    private val io = Executors.newSingleThreadExecutor()
    private var status by mutableStateOf("Not paired")
    private val lines = mutableStateListOf<Line>()
    private var communities by mutableStateOf(emptyList<Choice>())
    private var community by mutableStateOf<Choice?>(null)
    private var channels by mutableStateOf(emptyList<Choice>())
    private var recipientPage = Screen.Solo
    private var defaultSoloId: String? = null
    private val lastSoloKey get() = "lastSolo:${pairing?.relayUrl}:$me"
    private fun defaultSolo(): Choice? {
        val last = SecretStore.prefs(this).getString(lastSoloKey, null)
        return soloAgents.find { it.id == defaultSoloId }
            ?: soloAgents.find { it.id == last }
            ?: soloAgents.singleOrNull()
    }
    private var recipient by mutableStateOf<Choice?>(null)
    private var soloAgents by mutableStateOf(emptyList<Choice>())
    private var agents by mutableStateOf(emptyList<Choice>())
    private var channel by mutableStateOf<Choice?>(null)
    private var agent by mutableStateOf<Choice?>(null)
    private var screen by mutableStateOf(Screen.Home)
    private var origin = Screen.Messages
    private var editorParent = Screen.Chat
    private var query by mutableStateOf("")
    private var feed by mutableStateOf(listOf<Update>())
    private var participants by mutableStateOf(listOf<Choice>())
    private val preview get() = packageName.endsWith(".wearpreview") && (applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0)
    private val samples = mutableMapOf<String, MutableList<Line>>()

    private var contact by mutableStateOf<Choice?>(null)
    private var selected by mutableStateOf<MessageTarget?>(null)
    private var filterText by mutableStateOf("")
    private var replyDraft by mutableStateOf("")
    private var pending by mutableStateOf(false)
    private var replyDestination: Pair<Choice?, Choice?>? = null
    private val replyInput = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        val destination = replyDestination
        replyDestination = null
        if (result.resultCode == RESULT_OK && screen == Screen.Chat && destination == (channel to agent)) {
            val text = result.data?.let { RemoteInput.getResultsFromIntent(it) }?.getCharSequence("reply")
            if (!text.isNullOrBlank()) deliver(text.toString())
        }
    }

    private fun composeReply() {
        val label = if (channel?.icon == BuzzIcon.Solo && agents.size > 1) "Reply to ${agentLabel()}" else "Reply"
        val intent = RemoteInputIntentHelper.createActionRemoteInputIntent()
        RemoteInputIntentHelper.putTitleExtra(intent, agentLabel())
        RemoteInputIntentHelper.putRemoteInputsExtra(intent, listOf(RemoteInput.Builder("reply")
            .setLabel(label).setAllowFreeFormInput(true).build()))
        replyDestination = channel to agent
        try {
            replyInput.launch(intent)
        } catch (_: android.content.ActivityNotFoundException) {
            replyDestination = null
            edit(Screen.Chat)
        }
    }

    override fun onNewIntent(intent: android.content.Intent) {
        super.onNewIntent(intent)
        if (!intent.hasExtra("tileChat")) return
        setIntent(intent)
        if (channels.isNotEmpty()) openTile()
    }

    private fun openTile() {
        val id = intent.getStringExtra("tileChat") ?: return
        intent.removeExtra("tileChat")
        query = ""
        screen = Screen.Messages
        channels.firstOrNull { it.directPeer != null && it.id == id }?.let {
            origin = Screen.Messages
            open(it)
        }
    }

    private fun refreshTile(relay: RelayConnection, rooms: List<Choice>) {
        val direct = rooms.filter { it.directPeer != null }.associateBy { it.id }
        val photos = media
        lifecycleScope.launch(kotlinx.coroutines.Dispatchers.IO) {
            // Tile queries and photos should never block opening a conversation.
            val ids = runCatching {
                recentDmIds(direct.mapValues { checkNotNull(it.value.directPeer) }) { remaining ->
                    relay.query(filter(9).put("#h", JSONArray(remaining)).put("limit", 40))
                }
            }.getOrNull() ?: return@launch
            publishChats(ids.mapNotNull(direct::get), photos) { connection === relay && !isDestroyed }
        }
    }

    private fun demo() {
        defaultSoloId = "fin"
        soloAgents = listOf(Choice("fin", "Fin", isAgent = true), Choice("bee", "Bee", isAgent = true))
        status = "Connected"
        val mia = Choice("mia", "Mia Chen", icon = BuzzIcon.Direct, directPeer = "mia")
        val team = Choice("design", "buzz-design")
        val solo = Choice("solo", "Trip ideas", icon = BuzzIcon.Solo)
        channels = listOf(team, mia, solo, Choice("group", "Group ideas", icon = BuzzIcon.Solo), Choice("mobile", "mobile"), Choice("plans", "planning", icon = BuzzIcon.Lock))
        channels = channels + listOf("Kai Lee", "Jo Kim", "Sam Ray", "Ari Shah", "Eli Ross").map {
            Choice(it, it, icon = BuzzIcon.Direct, directPeer = it)
        }
        io.execute { publishChats(channels, null) { true } }
        val now = System.currentTimeMillis() / 1000
        feed = listOf(
            Update(team, mia, "Preview ready.", "Unread", true, now),
            Update(mia, mia, "Walk at lunch?", "Today", true, now - 300),
            Update(channels.first { it.id == "group" }, Choice("fin", "Fin", isAgent = true), "Ready for a walk?", "Today", true, now - 600),
            Update(solo, Choice("fin", "Fin", isAgent = true), "I found three routes.", "Yesterday", true, now - 86400),
        )
    }

    // Who is working right now, and until when we believe it without a fresh signal.
    private val working = HashMap<String, Long>()
    private var busy by mutableStateOf<String?>(null)
    private val main = Handler(Looper.getMainLooper())
    private val expireBusy = Runnable(::refreshBusy)

    private var media by mutableStateOf<MediaFetcher?>(null)
    private var viewing by mutableStateOf<String?>(null)

    private var pairing by mutableStateOf<Pairing?>(null)
    @Volatile private var connection: RelayConnection? = null
    private var me: String = ""
    private var subscription: String? = null
    private val shown = HashSet<String>()

    // The phone can pair, or pair again, while this screen is open.
    private val onPaired = SharedPreferences.OnSharedPreferenceChangeListener { _, name ->
        if (!preview && name == "key") runOnUiThread(::reconnect)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        SecretStore.prefs(this).registerOnSharedPreferenceChangeListener(onPaired)
        setContent {
            BuzzWatchTheme(pairing?.outgoingArgb) {
                BackHandler(enabled = screen != Screen.Home, onBack = ::back)
                // The Wear OS way back: swipe from the left edge. The screen
                // you would return to shows underneath as you drag. From the
                // home screen, the same swipe leaves the app.
                val pages = androidx.compose.runtime.saveable.rememberSaveableStateHolder()
                val inboxPager = rememberPagerState { 2 }
                SwipeToDismissBox(
                    userSwipeEnabled = screen != Screen.Inbox || status != "Connected" || inboxPager.currentPage == 0,
                    onDismissed = { if (screen == Screen.Home) finish() else back() },
                    backgroundKey = previous(screen) ?: SwipeToDismissKeys.Background,
                    contentKey = screen,
                ) { isBackground ->
                    val shown = if (isBackground) previous(screen) else screen
                    if (shown != null) {
                        if (shown in listOf(Screen.Messages, Screen.Search, Screen.Inbox)) {
                            pages.SaveableStateProvider(shown.name) { Show(shown, inboxPager) }
                        } else Show(shown, inboxPager)
                    }
                }
            }
        }
        if (preview) { demo(); openTile() } else reconnect()
    }

    @Composable
    private fun Show(shown: Screen, inboxPager: PagerState) {
        when (shown) {
            Screen.Chat -> Conversation(status, channel?.name ?: "Buzz", lines, busy, media,
                onView = { viewing = it; screen = Screen.Image },
                enabled = status == "Connected" && channel != null,
                onReply = ::composeReply, participantCount = participants.size,
                agent = agent, canChangeAgent = agents.size > 1 && channel?.icon != BuzzIcon.Direct,
                onAgents = {
                    filterText = ""
                    screen = Screen.Agents
                },
                onPeople = {
                    filterText = ""
                    contact = participants.singleOrNull()
                    screen = if (contact == null) Screen.People else Screen.Contact
                },
                onActions = {
                    selected = it.target
                    replyDraft = ""
                    screen = Screen.React
                })
            Screen.People -> People(participants, media, filterText, { edit(shown) }) {
                contact = it
                screen = Screen.Contact
            }
            Screen.Contact -> contact?.let { person ->
                Profile(person, media, channel?.directPeer != person.id &&
                    !(channel?.icon == BuzzIcon.Solo && participants.size == 1)) { direct(person) }
            }
            Screen.React -> Reactions(ranking().six(), ::react, {
                filterText = ""
                screen = Screen.More
            }, { edit(Screen.React) })
            Screen.More -> EmojiCatalog(filterText, { edit(shown) }) {
                react(it)
            }
            Screen.Communities -> Picker("Community", communities, community?.id, media) { enter(it) }
            Screen.Solo, Screen.DM -> {
                val choices = if (shown == Screen.Solo) soloAgents else channels
                    .filter { it.directPeer != null }.distinctBy { it.directPeer }
                People(choices, media, filterText, { edit(shown) },
                    title = if (shown == Screen.Solo) "Agents" else "Contacts") {
                    if (shown == Screen.Solo) SecretStore.prefs(this).edit().putString(lastSoloKey, it.id).apply()
                    recipientPage = shown
                    recipient = it
                    screen = Screen.Compose
                }
            }
            Screen.Agents -> Picker(if (agents.isEmpty()) "No agents" else "Agents", agents, agent?.id, media) {
                if (preview) agent = it else choose(it)
                back()
            }
            Screen.Type -> Type(when (editorParent) {
                Screen.Compose -> recipient?.name ?: "Message"
                Screen.Solo, Screen.DM -> "Search"
                Screen.Chat -> agentLabel()
                Screen.React -> "Reply"
                else -> editorParent.label
            }, onSend = {
                when (editorParent) {
                    Screen.Chat -> deliver(it)
                    Screen.React -> {
                        replyDraft = it
                        back()
                        if (it.isNotBlank()) perform(it.trim(), reaction = false)
                    }
                    Screen.Solo, Screen.DM, Screen.People, Screen.More -> { filterText = it; back() }
                    else -> { query = it; back() }
                }
            }, initial = when (editorParent) {
                Screen.Chat -> ""
                Screen.React -> replyDraft
                Screen.Solo, Screen.DM, Screen.People, Screen.More -> filterText
                else -> query
            })
            Screen.Image -> FullImage(viewing, media) { screen = Screen.Chat }
            else -> if (status == CONNECTING && shown != Screen.Home) Connecting(CONNECTING) else
                Directory(shown, channels, feed, inboxPager, media, status, community?.name?.takeIf { communities.size > 1 },
                    query, preview, recipient, recipientPage == Screen.Solo, markRead = { entry ->
                        feed = feed.map { if (it.eventId == entry.eventId) it.copy(markedRead = true, day = it.dateLabel) else it }
                    }, navigate = {
                        if (it == Screen.Solo && shown == Screen.Compose) {
                            filterText = ""
                            screen = Screen.Solo
                            return@Directory
                        }
                        if (it == Screen.Solo || it == Screen.DM) {
                            recipientPage = it
                            recipient = if (it == Screen.Solo) defaultSolo() else null
                            filterText = ""
                        }
                        if (it == Screen.New) origin = shown
                        if (it == Screen.Type) edit(shown) else {
                            query = ""
                            screen = if (it == Screen.Solo && recipient != null) Screen.Compose else it
                        }
                    }, open = { origin = shown; open(it) })
        }
    }

    private fun edit(parent: Screen) {
        editorParent = parent
        screen = Screen.Type
    }

    override fun onResume() {
        super.onResume()
        if (connection == null && status == "Disconnected") reconnect()
    }

    override fun onDestroy() {
        main.removeCallbacks(expireBusy)
        SecretStore.prefs(this).unregisterOnSharedPreferenceChangeListener(onPaired)
        io.execute { connection?.close() }
        io.shutdown()
        super.onDestroy()
    }

    private fun reconnect() {
        val all = SecretStore.loadAll(this)
        val paired = SecretStore.load(this) ?: return
        // A new account must never inherit the previous conversation or its actions.
        if (pairing != paired) {
            channels = emptyList()
            agents = emptyList()
            agent = null
            replyDestination = null
            screen = Screen.Home
            channel = null
            selected = null
            contact = null
            participants = emptyList()
            lines.clear()
            feed = emptyList()
        }
        soloAgents = emptyList()
        recipient = null
        pairing = paired
        if (intent.hasExtra("tileChat")) screen = Screen.Messages
        communities = all.map { Choice(it.relayUrl, it.name) }
        community = Choice(paired.relayUrl, paired.name)
        status = CONNECTING
        io.execute {
            connection?.close()
            connection = null
            subscription = null
            try {
                val key = WatchKey.fromHex(paired.secretHex)
                media = MediaFetcher(paired.relayUrl, key)
                val relay = RelayConnection(paired.relayUrl, key, onLost = {
                    runOnUiThread {
                        connection = null
                        status = "Disconnected"
                    }
                })
                relay.connect()
                me = key.pubkey
                connection = relay
                val found = myChannels(relay)
                val prefs = SecretStore.prefs(this)
                val stored = prefs.getString("channel:${paired.relayUrl}", null) ?: prefs.getString("channel", null)
                val first = found.firstOrNull { it.id == stored }
                    ?: found.firstOrNull { it.name == "watch" }
                    ?: found.firstOrNull()
                runOnUiThread {
                    channels = found
                    status = "Connected"
                    openTile()
                }
                if (first != null) {
                    val updates = recent(relay, found)
                    runOnUiThread { if (connection === relay) feed = updates }
                    refreshTile(relay, found)
                }
            } catch (error: Exception) {
                runOnUiThread { status = "Can't connect: ${error.message ?: error.javaClass.simpleName}" }
            }
        }
    }

    /** The channels this identity is a member of, by name. */
    private fun myChannels(relay: RelayConnection): List<Choice> {
        val memberships = relay.query(filter(39002).put("#p", JSONArray(listOf(me))))
        val ids = memberships.mapNotNull { it.tag("d") }.distinct()
        if (ids.isEmpty()) return emptyList()
        val rooms = relay.query(filter(39000).put("#d", JSONArray(ids)))
            .groupBy { it.tag("d") }
            .mapNotNull { (id, versions) ->
                val event = versions.maxBy { it.createdAt }
                val icon = when {
                    event.tag("t") in listOf("dm", "group_dm") -> BuzzIcon.Direct
                    event.tags.any { it.take(2) == listOf("t", "buzz.solo") } -> BuzzIcon.Solo
                    event.tags.any { it.firstOrNull() == "private" } -> BuzzIcon.Lock
                    else -> BuzzIcon.Channel
                }
                if (id == null) return@mapNotNull null
                val name = event.tag("name").orEmpty()
                val peer = if (icon == BuzzIcon.Direct) memberships.firstOrNull { it.tag("d") == id }
                    ?.tags?.firstOrNull { it.firstOrNull() == "p" && it.getOrNull(1) != me }?.getOrNull(1) else null
                Choice(id, name.ifBlank { "DM" }, peer, icon, peer.takeIf { event.tag("t") == "dm" })
            }
        val solos = rooms.filter { it.icon == BuzzIcon.Solo }.map { it.id }.toSet()
        val agentIds = memberships.filter { it.tag("d") in solos }
            .groupBy { it.tag("d") }.values.flatMap { versions ->
                val others = versions.maxBy { it.createdAt }.tags.filter {
                    it.firstOrNull() == "p" && it.size > 1 && it[1] != me
                }
                others.filter { others.size == 1 || "bot" in it.drop(2) }.map { it[1] }
            }.distinct()
        val bestie = pairing?.bestie
        val candidates = (agentIds + listOfNotNull(bestie)).distinct()
        val peers = profiles(relay, (rooms.mapNotNull { it.picture } + candidates).distinct())
        val choices = candidates.mapNotNull(peers::get).map { it.copy(isAgent = true) }.sortedBy { it.name.lowercase() }
        runOnUiThread { if (connection === relay) { defaultSoloId = bestie; soloAgents = choices } }
        return rooms.map { room ->
            val person = peers[room.picture]
            if (person == null) room.copy(picture = null) else room.copy(
                name = if (room.name.lowercase() in listOf("dm", "direct message")) person.name else room.name,
                picture = person.picture, isAgent = person.isAgent)
        }.sortedBy { it.name.lowercase() }
    }

    private fun profiles(relay: RelayConnection, ids: List<String>): Map<String, Choice> {
        if (ids.isEmpty()) return emptyMap()
        return relay.query(filter(0).put("authors", JSONArray(ids.distinct()))).groupBy { it.pubkey }
            .mapValues { (id, events) ->
                val latest = events.maxBy { it.createdAt }
                val (name, picture) = profile(latest)
                // A visual hint only. Never use this to authorize an agent.
                Choice(id, name ?: id.take(8), picture, isAgent = latest.tags.any { it.size == 4 && it[0] == "auth" })
            }
    }

    private fun recent(relay: RelayConnection, rooms: List<Choice>): List<Update> {
        val directory = rooms.associateBy { it.id }
        val events = relay.query(filter(9).put("#h", JSONArray(directory.keys.toList())).put("limit", 120))
            .filter { it.pubkey != me }.distinctBy { it.id }.sortedByDescending { it.createdAt }
        val people = profiles(relay, events.map { it.pubkey })
        val today = java.time.LocalDate.now()
        return events.mapNotNull { event ->
            val room = directory[event.tag("h")] ?: return@mapNotNull null
            val date = java.time.Instant.ofEpochSecond(event.createdAt).atZone(java.time.ZoneId.systemDefault()).toLocalDate()
            val day = when (date) {
                today -> "Today"
                today.minusDays(1) -> "Yesterday"
                else -> date.toString()
            }
            Update(room, people[event.pubkey] ?: Choice(event.pubkey, event.pubkey.take(8)), event.content, day,
                room.icon == BuzzIcon.Direct || event.tags.any { it.take(2) == listOf("p", me) }, event.createdAt, event.id)
        }
    }

    /** Switch to another paired community; return to the watch home screen. */
    private fun enter(picked: Choice) {
        screen = Screen.Home
        if (picked.id == community?.id) return
        feed = emptyList()
        SecretStore.choose(this, picked.id)
        channel = null
        channels = emptyList()
        agents = emptyList()
        agent = null
        lines.clear()
        shown.clear()
        working.clear()
        refreshBusy()
        reconnect()
    }

    private fun open(picked: Choice) {
        selected = null
        screen = Screen.Chat
        if (preview) {
            channel = picked
            agents = listOf(Choice("fin", "Fin", isAgent = true), Choice("bee", "Bee", isAgent = true)).take(if (picked.id == "solo") 1 else 2)
            agent = agents.first()
            participants = when (picked.icon) {
                BuzzIcon.Direct -> listOf(picked)
                BuzzIcon.Solo -> agents
                else -> agents + listOf(Choice("mia", "Mia Chen"), Choice("sam", "Sam"))
            }
            lines.clear()
            lines.addAll(samples.getOrPut(picked.id) {
                mutableListOf(
                    Line(MessageTarget(picked.id, "first", participants.first().id), false, feed.firstOrNull { it.room == picked }?.preview ?: "Hello!"),
                    Line(MessageTarget(picked.id, "second", "me"), true, "Looks good!"),
                )
            })
            busy = if (picked.id == "design") "Mia is typing" else null
            return
        }
        val relay = connection ?: return
        agents = emptyList()
        agent = null
        channel = null
        lines.clear()
        participants = emptyList()
        busy = null
        io.execute { runCatching { load(relay, picked) }.onFailure {
            runOnUiThread { status = "Could not load conversation" }
        } }
    }

    /** Switch the conversation to [picked]: its agents, its recent messages, then live ones. */
    private fun load(relay: RelayConnection, picked: Choice) {
        subscription?.let(relay::unsubscribe)
        val members = relay.query(filter(39002).put("#d", JSONArray(listOf(picked.id))).put("limit", 1))
            .maxByOrNull { it.createdAt }?.tags.orEmpty()
            .filter { it.size > 1 && it[0] == "p" && it[1] != me }
        val ids = members.map { it[1] }.distinct().ifEmpty { listOfNotNull(picked.directPeer) }
        val bots = if (picked.icon == BuzzIcon.Solo && ids.size == 1) ids
            else members.filter { "bot" in it.drop(2) }.map { it[1] }.distinct()
        val names = profiles(relay, (ids.take(4) + bots).distinct())
        val people = ids.map { id -> names[id] ?: Choice(id, id.take(8) + "…") }
        val found = people.filter { it.id in bots }.map { it.copy(isAgent = true) }.sortedBy { it.name.lowercase() }
        val prefs = SecretStore.prefs(this)
        val history = relay.query(filter(9).put("#h", JSONArray(listOf(picked.id))).put("limit", 10))
            .sortedBy { it.createdAt }
        val saved = prefs.getString("agent:${picked.id}", null)
        val latestSender = if (picked.icon == BuzzIcon.Solo && found.size > 1)
            history.lastOrNull { it.pubkey in bots }?.pubkey else null
        val chosen = found.find { it.id == saved } ?: found.find { it.id == latestSender } ?: found.firstOrNull()
        pairing?.let { prefs.edit().putString("channel:${it.relayUrl}", picked.id).apply() }
        runOnUiThread {
            participants = people
            channel = picked
            agents = found
            agent = chosen
            lines.clear()
            shown.clear()
            working.clear()
            refreshBusy()
            history.forEach(::show)
        }
        subscription = relay.subscribe(picked.id) { event -> runOnUiThread { if (channel?.id == picked.id && connection === relay) show(event) } }
        ids.drop(4).filterNot(names::containsKey).chunked(100).forEach { batch ->
            val extra = runCatching { profiles(relay, batch) }.getOrElse { return@forEach }
            runOnUiThread {
                if (connection === relay && channel?.id == picked.id) participants = participants.map { extra[it.id] ?: it }
            }
        }
    }

    private fun show(event: NostrEvent) {
        if (event.kind == ACTIVITY) {
            // Agents repeat this every few seconds while they work.
            if (event.pubkey != me) {
                working[event.pubkey] = System.currentTimeMillis() + ACTIVITY_TTL_MS
                refreshBusy()
            }
            return
        }
        // A message from someone ends their indicator: the answer has arrived.
        if (working.remove(event.pubkey) != null) refreshBusy()
        if (!shown.add(event.id)) return
        val media = attachments(event)
        // The attachment is shown as a picture, so its address is dropped from the text.
        var text = event.content
        for (item in media) {
            text = text.replace(Regex("!\\[[^\\]]*]\\(" + Regex.escape(item.url) + "\\)"), "").replace(item.url, "")
        }
        lines.add(Line(MessageTarget.from(channel?.id ?: return, event), mine = event.pubkey == me, text = text.trim(), media = media))
    }

    /** Recompute who is working, and keep checking until nobody is. */
    private fun refreshBusy() {
        main.removeCallbacks(expireBusy)
        val now = System.currentTimeMillis()
        working.values.removeAll { it <= now }
        busy = when (working.size) {
            0 -> null
            1 -> (agents.firstOrNull { it.id == working.keys.first() }?.name ?: "Someone") + " is working"
            else -> "${working.size} are working"
        }
        if (working.isNotEmpty()) main.postDelayed(expireBusy, 1000)
    }

    private val reactionKey get() = "reactions:${pairing?.relayUrl}:$me"

    private fun ranking(): QuickReactions {
        val saved = SecretStore.prefs(this).getString(reactionKey, null)
        val entries = JSONArray(saved ?: "[]")
        return QuickReactions((0 until entries.length()).associate {
            val entry = entries.getJSONArray(it)
            entry.getString(0) to entry.getInt(1)
        })
    }

    private fun react(glyph: String) = perform(glyph, reaction = true)

    private fun notifyUser(message: String) =
        android.widget.Toast.makeText(this, message, android.widget.Toast.LENGTH_SHORT).show()

    private fun perform(value: String, reaction: Boolean) {
        val target = selected ?: return
        if (pending || channel?.id != target.channel || lines.none { it.target == target }) return
        val relay = connection
        val scope = reactionKey
        if (!preview && (relay == null || status != "Connected")) return notifyUser("Not connected")
        pending = true
        io.execute {
            val result = runCatching {
                when {
                    preview -> java.util.UUID.randomUUID().toString()
                    reaction -> { checkNotNull(relay).react(target, value); "" }
                    else -> checkNotNull(relay).sendMessage(target.channel, value, target.replyTags)
                }
            }
            runOnUiThread {
                pending = false
                if (scope != reactionKey || connection !== relay) return@runOnUiThread
                val id = result.getOrElse { return@runOnUiThread notifyUser("Couldn’t send. Try again.") }
                if (reaction) {
                    val saved = JSONArray()
                    ranking().record(value).forEach { (glyph, count) -> saved.put(JSONArray(listOf(glyph, count))) }
                    SecretStore.prefs(this).edit().putString(scope, saved.toString()).apply()
                    if (preview) notifyUser("$value · Preview only")
                } else {
                    val line = Line(MessageTarget(target.channel, id, me, target.root), true, value)
                    if (preview) samples[target.channel]?.add(line)
                    if (channel?.id == target.channel && shown.add(id)) lines.add(line)
                }
                if (selected == target && screen in listOf(Screen.React, Screen.More)) screen = Screen.Chat
            }
        }
    }

    private fun direct(person: Choice) {
        if (pending || person !in participants) return
        val relay = connection
        if (!preview && (relay == null || status != "Connected")) return notifyUser("Not connected")
        pending = true
        io.execute {
            val result = runCatching { if (preview) person.id else checkNotNull(relay).openDirectMessage(person.id) }
            runOnUiThread {
                pending = false
                if (connection !== relay || screen != Screen.Contact || contact != person) return@runOnUiThread
                val id = result.getOrNull()
                val existing = channels.firstOrNull { it.id == id }
                if (id == null || (existing != null && existing.directPeer != person.id)) {
                    return@runOnUiThread notifyUser("Couldn’t open this conversation")
                }
                val dm = existing ?: Choice(id, person.name, person.picture, BuzzIcon.Direct, person.id)
                if (existing == null) channels = (channels + dm).sortedBy { it.name.lowercase() }
                open(dm)
            }
        }
    }

    private fun choose(picked: Choice) {
        agent = picked
        channel?.let { SecretStore.prefs(this).edit().putString("agent:${it.id}", picked.id).apply() }
    }

    private fun back() { screen = previous(screen) ?: Screen.Home }

    private fun previous(from: Screen): Screen? = when (from) {
        Screen.Home -> null
        Screen.Chat, Screen.New -> origin
        Screen.Compose -> if (recipientPage == Screen.Solo) Screen.New else recipientPage
        Screen.Solo -> if (recipient != null) Screen.Compose else Screen.New
        Screen.Type -> editorParent
        Screen.Contact -> if (participants.size == 1) Screen.Chat else Screen.People
        Screen.More -> Screen.React
        Screen.Image, Screen.Agents, Screen.People, Screen.React -> Screen.Chat
        Screen.DM, Screen.Channel -> Screen.New
        else -> Screen.Home
    }

    private fun agentLabel() = agent?.name ?: channel?.name ?: "Buzz"

    private fun deliver(text: String) {
        screen = Screen.Chat
        if (text.isBlank()) return
        if (preview) {
            val line = Line(MessageTarget(channel?.id ?: return, java.util.UUID.randomUUID().toString(), "me"), true, text.trim())
            samples[channel?.id]?.add(line)
            lines.add(line)
            busy = null
        } else send(text.trim())
    }

    private fun send(text: String) {
        val relay = connection ?: return
        val target = channel ?: return
        // Agents answer only when mentioned, so each message mentions the chosen one.
        val mention = listOfNotNull(agent?.let { listOf("p", it.id) })
        io.execute {
            try {
                val id = relay.sendMessage(target.id, text, mention)
                runOnUiThread { if (channel?.id == target.id && shown.add(id)) lines.add(Line(MessageTarget(target.id, id, me), mine = true, text = text)) }
            } catch (error: Exception) {
                runOnUiThread { status = "Not sent: ${error.message ?: error.javaClass.simpleName}" }
            }
        }
    }
}

private fun filter(kind: Int) = JSONObject().put("kinds", JSONArray(listOf(kind)))

private fun NostrEvent.tag(name: String): String? = tags.firstOrNull { it.size > 1 && it[0] == name }?.get(1)

/** A profile's display name and picture address, where it has them. */
private fun profile(profile: NostrEvent): Pair<String?, String?> = runCatching {
    val json = JSONObject(profile.content)
    val name = json.optString("display_name").ifBlank { json.optString("name") }.ifBlank { null }
    name to json.optString("picture").ifBlank { null }
}.getOrDefault(null to null)

private const val ACTIVITY = 20002

// Matches the phone app: an indicator lasts this long without a fresh signal.
private const val ACTIVITY_TTL_MS = 8000L
private const val CONNECTING = "Connecting…"
