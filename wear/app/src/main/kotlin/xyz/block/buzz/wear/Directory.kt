package xyz.block.buzz.wear

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.wear.compose.foundation.lazy.*
import androidx.wear.compose.foundation.pager.HorizontalPager
import androidx.wear.compose.foundation.pager.PagerState
import androidx.wear.compose.material3.*
import xyz.block.buzz.wear.core.MediaFetcher

internal enum class Screen(val label: String) {
    Home("Buzz"), Inbox("Inbox"), Messages("Messages"), Search("Search"),
    New("New"), Solo("New Chat"), Compose("Message"), DM("New DM"), Channel("New Channel"),
    People("People"), Contact("Profile"), React("React"), More("More emoji"),
    Communities("Community"), Agents("Agents"), Chat(""), Type(""), Image("")
}

internal data class Update(val room: Choice, val author: Choice, val preview: String, val day: String, val addressed: Boolean, val createdAt: Long,
    val eventId: String = "${room.id}:$createdAt", val markedRead: Boolean = false,
    val dateLabel: String = if (day == "Unread") "Today" else day,
)

@Composable
internal fun Face(person: Choice, media: MediaFetcher?, size: Int = 30) {
    val url = person.picture.orEmpty()
    val poster = url.substringBefore("#buzz-anim=")
    val cutout = url != poster || (poster.startsWith("https://dwwgwmfqqjotj.cloudfront.net/avatars/") &&
        "/poster/" in poster && poster.endsWith(".png"))
    val shape = if (person.isAgent) RoundedCornerShape(30) else CircleShape
    val image by rememberPicture(poster.takeIf { it.isNotBlank() }, media, maxSide = 192)
    val frame = Modifier.size(size.dp)
    Box(if (cutout) frame else frame.clip(shape).background(Color(0xff414141)),
        contentAlignment = Alignment.Center) {
        image?.let {
            androidx.compose.foundation.Image(it, null, Modifier.fillMaxSize(),
                contentScale = if (cutout) androidx.compose.ui.layout.ContentScale.Fit else androidx.compose.ui.layout.ContentScale.Crop)
        } ?: Text(person.name.take(1).uppercase(), color = Color.White, fontSize = (size * .48f).sp)
    }
}

@Composable
internal fun Directory(
    page: Screen, rooms: List<Choice>, feed: List<Update>, pager: PagerState, media: MediaFetcher?,
    status: String, community: String?, query: String, preview: Boolean, recipient: Choice?, solo: Boolean,
    markRead: (Update) -> Unit, navigate: (Screen) -> Unit, open: (Choice) -> Unit,
) {
    if (page == Screen.Home) {
        WatchHome(community, navigate)
        return
    }
    if (page == Screen.Inbox && status == "Connected") {
        Inbox(feed, pager, media, markRead, open)
        return
    }
    val list = rememberScalingLazyListState(initialCenterItemIndex = 0)
    var expanded by rememberSaveable { mutableStateOf(listOf("Unread")) }
    val groups = buildList {
        if (preview) {
            add("Unread" to rooms.take(2))
            add("Design" to rooms.filter { it.icon == BuzzIcon.Channel })
        }
        add("Solo Chats" to rooms.filter { it.icon == BuzzIcon.Solo })
        add("All Channels" to rooms.filter { it.icon == BuzzIcon.Channel || it.icon == BuzzIcon.Lock })
        add("DMs" to rooms.filter { it.icon == BuzzIcon.Direct })
    }
    ScreenScaffold(scrollState = list) { padding ->
        ScalingLazyColumn(
            state = list, modifier = Modifier.fillMaxSize(), autoCentering = null,
            contentPadding = padding.withScrollClearance(),
            verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            item {
                if (page == Screen.Compose && solo) {
                    Text(recipient?.name.orEmpty(), style = MaterialTheme.typography.titleMedium,
                        maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.padding(horizontal = 18.dp))
                } else WatchTitle(if (page == Screen.Compose) recipient?.name ?: page.label else page.label)
            }
            if (page == Screen.Messages) {
                item { MenuRow("Create", BuzzIcon.Plus) { navigate(Screen.New) } }
            }
            when (page) {
                Screen.New -> {
                    val links = listOf(Screen.Solo to BuzzIcon.Solo, Screen.DM to BuzzIcon.Direct, Screen.Channel to BuzzIcon.Channel)
                    items(links) { (target, icon) -> MenuRow(target.label, icon) { navigate(target) } }
                }
                Screen.Compose, Screen.Channel -> {
                    if (page == Screen.Compose && recipient != null) item {
                        Face(recipient, media, if (solo) 36 else 50)
                    }
                    val label = if (page == Screen.Compose) "Message" else "Channel name"
                    item { MenuRow(label, BuzzIcon.Keyboard) { navigate(Screen.Type) } }
                    if (page == Screen.Compose && solo) item {
                        MenuRow("Change agent", BuzzIcon.Bot) { navigate(Screen.Solo) }
                    }
                    if (query.isNotEmpty()) item { Text(query) }
                }
                else -> when {
                    status != "Connected" -> item { Text(if (status == "Not paired") "Open Buzz on your phone, then Settings → Pair watch." else status) }
                    page == Screen.Search -> {
                        item { MenuRow(query.ifEmpty { "Name" }, BuzzIcon.Search) { navigate(Screen.Type) } }
                        val matches = rooms.filter { it.name.contains(query, true) }
                        if (matches.isEmpty()) item { Text("No matches") }
                        items(matches) { RoomRow(it, media, open) }
                    }
                    else -> {
                        if (rooms.isEmpty()) item { Text("No conversations") }
                        for ((title, choices) in groups) {
                            if (choices.isEmpty()) continue
                            val shown = title in expanded
                            item {
                                Button(
                                    onClick = { expanded = if (shown) expanded - title else expanded + title },
                                    colors = ButtonDefaults.buttonColors(containerColor = MaterialTheme.colorScheme.surfaceContainerHigh, contentColor = Color.White),
                                    modifier = Modifier.fillMaxWidth().semantics {
                                        stateDescription = if (shown) "Expanded" else "Collapsed"
                                    },
                                ) {
                                    Text(title, modifier = Modifier.weight(1f), maxLines = 1)
                                    Box(Modifier.rotate(if (shown) 0f else -90f)) { Glyph(BuzzIcon.ChevronDown, 17.dp, Color.White) }
                                }
                            }
                            if (shown) items(choices) { RoomRow(it, media, open, nested = true) }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun RoomRow(room: Choice, media: MediaFetcher?, open: (Choice) -> Unit, nested: Boolean = false) {
    Button(
        onClick = { open(room) },
        modifier = Modifier.fillMaxWidth(),
        colors = if (nested) ButtonDefaults.childButtonColors() else ButtonDefaults.filledTonalButtonColors(),
        icon = { if (room.icon == BuzzIcon.Direct) Face(room, media) else Glyph(room.icon, color = Color.White) },
        label = { Text(room.name, maxLines = 1, overflow = TextOverflow.Ellipsis) })
}

@Composable
internal fun MenuRow(title: String, icon: BuzzIcon, action: () -> Unit) {
    Button(onClick = action, modifier = Modifier.fillMaxWidth().height(44.dp), contentPadding = PaddingValues(horizontal = 16.dp, vertical = 8.dp), colors = ButtonDefaults.filledTonalButtonColors(),
        icon = { Glyph(icon, color = Color.White) }, label = { Text(title, maxLines = 1, overflow = TextOverflow.Ellipsis) })
}

@Composable
internal fun RoundAction(icon: BuzzIcon, label: String, action: () -> Unit, primary: Boolean = false, enabled: Boolean = true) {
    IconButton(onClick = action, enabled = enabled,
        colors = if (primary) IconButtonDefaults.filledIconButtonColors() else IconButtonDefaults.filledTonalIconButtonColors(),
        modifier = Modifier.size(if (primary) 50.dp else 42.dp).semantics { contentDescription = label }) {
        Glyph(icon, color = if (primary) Color.Black else Color.White)
    }
}

@Composable
internal fun WatchTitle(title: String) {
    ListHeader(Modifier.fillMaxWidth()) {
        Text(title, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

@Composable
private fun ActivityCard(entry: Update, media: MediaFetcher?, markRead: () -> Unit, open: () -> Unit) {
    if (entry.markedRead) {
        ActivityContent(entry, media, Modifier, open)
        return
    }
    val state = rememberRevealState()
    val label = "Mark as read"
    SwipeToReveal(
        revealState = state,
        // Leave the middle for Inbox paging and the leading edge for Back.
        gestureInclusion = SwipeToRevealDefaults.gestureInclusion(state, edgeZoneFraction = .58f),
        onSwipePrimaryAction = markRead,
        primaryAction = {
            PrimaryActionButton(
                onClick = markRead,
                icon = { Glyph(BuzzIcon.Check, 26.dp, Color.Black) },
                text = { Text(label) },
                containerColor = Color.White, contentColor = Color.Black,
                modifier = Modifier.height(SwipeToRevealDefaults.LargeActionButtonHeight)
                    .semantics { contentDescription = label },
            )
        },
    ) {
        ActivityContent(entry, media, Modifier.semantics {
            customActions = listOf(CustomAccessibilityAction(label) { markRead(); true })
        }, open)
    }
}

@Composable
private fun ActivityContent(entry: Update, media: MediaFetcher?, modifier: Modifier, open: () -> Unit) {
    val room = entry.room
    val source = if (room.icon == BuzzIcon.Direct) "DM" else room.name
    val age by produceState(0L, entry.createdAt) {
        while (true) {
            val seconds = (System.currentTimeMillis() / 1000 - entry.createdAt).coerceAtLeast(0)
            value = seconds / 60
            kotlinx.coroutines.delay((60 - seconds % 60) * 1000)
        }
    }
    val time = when {
        age < 1 -> "Now"
        age < 60 -> "${age}m"
        age < 1440 -> "${age / 60}h"
        else -> "${age / 1440}d"
    }
    AppCard(
        onClick = open,
        modifier = modifier.fillMaxWidth(),
        appImage = { Face(entry.author, media, 24) },
        appName = { Text(source, maxLines = 1, overflow = TextOverflow.Ellipsis) },
        time = {
            if (entry.markedRead) {
                Box(Modifier.padding(end = 3.dp).semantics { contentDescription = "Read" }) {
                    Glyph(BuzzIcon.Check, 16.dp, Color.White)
                }
            }
            Text(time, maxLines = 1)
        },
        title = { Text(entry.author.name, maxLines = 1, overflow = TextOverflow.Ellipsis) },
    ) {
        Text(entry.preview, maxLines = 3, overflow = TextOverflow.Ellipsis)
    }
}

@Composable
private fun Inbox(feed: List<Update>, pager: PagerState, media: MediaFetcher?, markRead: (Update) -> Unit, open: (Choice) -> Unit) {
    HorizontalPagerScaffold(pagerState = pager) {
        HorizontalPager(state = pager, modifier = Modifier.fillMaxSize()) { index ->
            val activity = index == 1
            val groups = remember(feed, activity) {
                val seen = mutableSetOf<String>()
                feed.filter { entry ->
                    when {
                        !activity -> seen.add(entry.room.id)
                        entry.room.icon == BuzzIcon.Direct -> seen.add(entry.room.id)
                        else -> entry.addressed
                    }
                }.take(30).groupBy { if (activity) it.day else "" }
                    .toList().sortedBy { (day, _) -> day != "Unread" }
            }
            val list = rememberScalingLazyListState(initialCenterItemIndex = 0)
            ScreenScaffold(scrollState = list) { padding ->
                ScalingLazyColumn(
                    state = list, modifier = Modifier.fillMaxSize(), autoCentering = null,
                    contentPadding = padding.withScrollClearance(), verticalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    item { WatchTitle(if (activity) "All Activity" else "Updates") }
                    if (groups.isEmpty()) item { Text(if (activity) "No recent activity" else "No recent updates") }
                    for ((day, entries) in groups) {
                        if (day.isNotEmpty()) item {
                            ListSubHeader(
                                modifier = Modifier.height(28.dp),
                                contentPadding = PaddingValues(horizontal = 14.dp, vertical = 2.dp),
                            ) { Text(day) }
                        }
                        items(entries, key = { it.eventId }) { entry ->
                            ActivityCard(entry, media, { markRead(entry) }) { open(entry.room) }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun WatchHome(community: String?, navigate: (Screen) -> Unit) {
    ScreenScaffold { padding ->
        BoxWithConstraints(Modifier.fillMaxSize()) {
            val height = maxHeight
            val links = listOf(
                Screen.Inbox to BuzzIcon.Inbox,
                Screen.Messages to BuzzIcon.Solo,
                Screen.Search to BuzzIcon.Search,
            )
            Row(
                Modifier.align(Alignment.TopCenter).padding(top = padding.calculateTopPadding())
                    .height(height * .20f).then(
                        if (community == null) Modifier else Modifier.clickable(
                            onClickLabel = "Switch community",
                        ) { navigate(Screen.Communities) }.padding(horizontal = 8.dp)
                    ),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text("Buzz", style = MaterialTheme.typography.titleMedium, maxLines = 1)
                if (community != null) Glyph(BuzzIcon.ChevronDown, 16.dp, Color.White)
            }
            ButtonGroup(
                expansionWidth = 12.dp,
                modifier = Modifier.align(Alignment.Center).fillMaxWidth(),
                contentPadding = PaddingValues(horizontal = maxWidth * .06f),
            ) {
                links.forEach { (target, icon) ->
                    val presses = remember { MutableInteractionSource() }
                    val pressed by presses.collectIsPressedAsState()
                    val buttonHeight by androidx.compose.animation.core.animateDpAsState(
                        targetValue = height * if (pressed) .46f else .405f,
                        animationSpec = MaterialTheme.motionScheme.fastSpatialSpec(),
                        label = "Home button height",
                    )
                    IconButton(
                        onClick = { navigate(target) },
                        interactionSource = presses,
                        modifier = Modifier.weight(1f).animateWidth(presses)
                            .height(buttonHeight)
                            .semantics { contentDescription = target.label },
                        shapes = IconButtonDefaults.animatedShapes(
                            shape = RoundedCornerShape(30), pressedShape = CircleShape,
                        ),
                        colors = if (pressed) IconButtonDefaults.filledIconButtonColors()
                            else IconButtonDefaults.filledTonalIconButtonColors(),
                    ) {
                        Box(Modifier.clearAndSetSemantics {}) {
                            Glyph(icon, 26.dp, if (pressed) Color.Black else Color.White)
                        }
                    }
                }
            }
            EdgeButton(
                onClick = { navigate(Screen.New) },
                modifier = Modifier.align(Alignment.BottomCenter).semantics { contentDescription = "Create" },
                buttonSize = EdgeButtonSize.ExtraSmall,
                colors = ButtonDefaults.filledTonalButtonColors(),
            ) { Box(Modifier.clearAndSetSemantics {}) { Glyph(BuzzIcon.Plus, 24.dp, Color.White) } }
        }
    }
}

// Let the last row scroll into the wide part of the watch, above any pager dots.
@Composable
internal fun PaddingValues.withScrollClearance(): PaddingValues {
    val screen = androidx.compose.ui.platform.LocalConfiguration.current
    val direction = androidx.compose.ui.platform.LocalLayoutDirection.current
    return PaddingValues(
        start = calculateStartPadding(direction),
        top = calculateTopPadding(),
        end = calculateEndPadding(direction),
        bottom = maxOf(calculateBottomPadding(), (screen.screenHeightDp * if (screen.isScreenRound) .35f else .12f).dp),
    )
}
