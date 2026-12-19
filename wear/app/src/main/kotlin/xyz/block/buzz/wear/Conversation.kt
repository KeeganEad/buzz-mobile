package xyz.block.buzz.wear

import android.graphics.BitmapFactory
import android.util.LruCache
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.Column
import androidx.compose.runtime.State
import androidx.compose.runtime.produceState
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import xyz.block.buzz.wear.core.Attachment
import xyz.block.buzz.wear.core.MediaFetcher
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.wrapContentHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.wear.compose.foundation.lazy.ScalingLazyColumn
import androidx.wear.compose.foundation.lazy.items
import androidx.wear.compose.foundation.lazy.rememberScalingLazyListState
import androidx.wear.compose.material.Button
import androidx.wear.compose.material.ButtonDefaults
import androidx.wear.compose.material.Colors
import androidx.wear.compose.material.MaterialTheme
import androidx.wear.compose.material3.ScreenScaffold
import androidx.wear.compose.material.Text

// Phone default for previews and older pairings (community_theme_preference.dart
// and chat_colors.dart). Only outgoing messages consume this color.
private val DefaultOutgoing = Color(0xFF2B4FE0)
private val LocalOutgoing = androidx.compose.runtime.compositionLocalOf { DefaultOutgoing }

private val BuzzColors = Colors(
    primary = Color.White,
    primaryVariant = Color.White,
    secondary = Color(0xFFC7C7C7),
    secondaryVariant = Color(0xFFC7C7C7),
    background = Color(0xFF000000),
    surface = Color(0xFF282828),
    error = Color(0xFFFF9592),
    onPrimary = Color(0xFF000000),
    onSecondary = Color(0xFF000000),
    onBackground = Color(0xFFFFFFFF),
    onSurface = Color(0xFFFFFFFF),
    onSurfaceVariant = Color(0xFFC7C7C7),
    onError = Color(0xFF191111),
)

@Composable
internal fun BuzzWatchTheme(outgoingArgb: Long?, content: @Composable () -> Unit) =
    MaterialTheme(colors = BuzzColors) {
        androidx.wear.compose.material3.MaterialTheme(
            colorScheme = androidx.wear.compose.material3.ColorScheme(
                primary = Color.White, onPrimary = Color.Black,
                primaryDim = Color.LightGray, primaryContainer = Color.White, onPrimaryContainer = Color.Black,
                secondary = Color.White, onSecondary = Color.Black,
                secondaryContainer = Color(0xff282828), onSecondaryContainer = Color.White,
                surfaceContainerLow = Color(0xff1c1c1c), surfaceContainer = Color(0xff282828),
                surfaceContainerHigh = Color(0xff383838), onSurface = Color.White,
                onSurfaceVariant = Color.LightGray, outline = Color.Gray, outlineVariant = Color.DarkGray,
            ),
        ) {
            val outgoing = outgoingArgb?.let { Color(it.toInt()) } ?: DefaultOutgoing
            androidx.compose.runtime.CompositionLocalProvider(LocalOutgoing provides outgoing) {
                androidx.wear.compose.material3.AppScaffold { content() }
            }
        }
    }

@Composable
internal fun Conversation(
    status: String,
    title: String,
    lines: List<Line>,
    busy: String?,
    media: MediaFetcher?,
    onView: (String) -> Unit,
    enabled: Boolean,
    onReply: () -> Unit,
    participantCount: Int, agent: Choice?, onAgents: () -> Unit,
    canChangeAgent: Boolean, onPeople: () -> Unit, onActions: (Line) -> Unit,
) {
    val list = rememberScalingLazyListState()
    // A round screen is narrowest at its top and bottom, so text keeps clear
    // of the edge by a share of the width, not a fixed margin.
    val inset = (LocalConfiguration.current.screenWidthDp * if (LocalConfiguration.current.isScreenRound) 0.1f else 0.04f).dp
    val connected = status == "Connected"

    // Keep the newest message in view.
    LaunchedEffect(lines.size, busy != null, canChangeAgent) {
        if (lines.isNotEmpty()) list.animateScrollToItem(1 + lines.size + (if (busy != null) 1 else 0) + (if (canChangeAgent) 1 else 0))
    }

    ScreenScaffold(scrollState = list) { padding ->
        ScalingLazyColumn(
            state = list,
            modifier = Modifier.fillMaxSize(),
            // Leave space below the last message for Reply.
            contentPadding = PaddingValues(top = padding.calculateTopPadding(), bottom = 58.dp),
            autoCentering = null,
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            item {
                Box(Modifier.fillMaxWidth().clickable(
                    enabled = connected && participantCount > 0,
                    onClickLabel = if (participantCount == 1) "View profile" else "View people",
                    onClick = onPeople,
                )) {
                    WatchTitle(if (connected) title else status)
                }
            }
            if (lines.isEmpty()) {
                item {
                    Text(
                        text = when {
                            status == "Not paired" -> "On your phone, open Buzz, then Settings, then Pair watch"
                            else -> "Ask your agent"
                        },
                        style = MaterialTheme.typography.body2,
                        color = MaterialTheme.colors.onSurfaceVariant,
                        textAlign = TextAlign.Center,
                        modifier = Modifier.fillMaxWidth().padding(horizontal = inset, vertical = 4.dp),
                    )
                }
            }
            items(lines) { line -> Bubble(line, inset, media, onView) { onActions(line) } }
            if (busy != null) {
                item {
                    TypingDots(busy)
                }
            }
            if (canChangeAgent) item {
                Row(
                    Modifier.fillMaxWidth(.84f).height(44.dp).clip(CircleShape)
                        .clickable(onClickLabel = "Change agent", onClick = onAgents),
                    horizontalArrangement = Arrangement.spacedBy(5.dp, Alignment.CenterHorizontally),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    agent?.let { Face(it, media, 22) } ?: Glyph(BuzzIcon.Bot, color = Color.White)
                    androidx.wear.compose.material3.Text(agent?.name ?: "Choose agent",
                        modifier = Modifier.weight(1f, fill = false),
                        maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Glyph(BuzzIcon.ChevronDown, 16.dp, Color.White)
                }
            }
            // Target the end even when the last bubble is taller than the screen.
            item { androidx.compose.foundation.layout.Spacer(Modifier.height(1.dp)) }
        }
        Box(Modifier.fillMaxSize(), contentAlignment = Alignment.BottomCenter) {
            androidx.wear.compose.material3.EdgeButton(
                onClick = onReply, enabled = enabled,
                buttonSize = androidx.wear.compose.material3.EdgeButtonSize.Small,
                colors = androidx.wear.compose.material3.ButtonDefaults.filledTonalButtonColors(),
            ) { androidx.wear.compose.material3.Text("Reply") }
        }
    }
}

@Composable
private fun TypingDots(label: String) {
    var step by remember { mutableStateOf(0) }
    LaunchedEffect(label) {
        while (true) { kotlinx.coroutines.delay(240); step = (step + 1) % 3 }
    }
    Row(Modifier.fillMaxWidth().padding(start = 22.dp)) {
        Row(Modifier.background(MaterialTheme.colors.surface, CircleShape).padding(7.dp)
            .semantics { contentDescription = label }, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
            repeat(3) { index ->
                Box(Modifier.size(5.dp).background(if (index == step) Color.White else Color.Gray, CircleShape))
            }
        }
    }
}

/** The bottom of an input screen: its actions, centred where a round screen is widest. */
@Composable
private fun BottomActions(content: @Composable () -> Unit) = Row(
    horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.CenterHorizontally),
    verticalAlignment = Alignment.CenterVertically,
    modifier = Modifier.fillMaxSize().wrapContentHeight(Alignment.Bottom).fillMaxWidth().padding(bottom = 12.dp),
) { content() }

@Composable
private fun SendButton(onSend: () -> Unit) = RoundAction(BuzzIcon.Check, "Send", onSend, primary = true)

/** Typing a message: the watch keyboard opens at once, then one button to confirm. */
@Composable
internal fun Type(
    agent: String,
    onSend: (String) -> Unit,
    initial: String,
) {
    var text by remember { mutableStateOf(initial) }
    val focus = remember { FocusRequester() }
    val inset = (LocalConfiguration.current.screenWidthDp * 0.12f).dp
    LaunchedEffect(Unit) { focus.requestFocus() }
    ScreenScaffold { padding ->
        Box(Modifier.padding(padding)) { WatchTitle(agent) }
        Box(Modifier.fillMaxSize().padding(horizontal = inset), contentAlignment = Alignment.Center) {
            BasicTextField(
                value = text,
                onValueChange = { text = it },
                textStyle = MaterialTheme.typography.body1.copy(
                    color = MaterialTheme.colors.onBackground,
                    textAlign = TextAlign.Center,
                ),
                cursorBrush = SolidColor(MaterialTheme.colors.primary),
                keyboardActions = androidx.compose.foundation.text.KeyboardActions(onDone = { onSend(text) }),
                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                maxLines = 4,
                modifier = Modifier.fillMaxWidth().focusRequester(focus),
                decorationBox = { field ->
                    if (text.isEmpty()) {
                        Text(
                            "Tap to type",
                            color = MaterialTheme.colors.onSurfaceVariant,
                            textAlign = TextAlign.Center,
                            modifier = Modifier.fillMaxWidth(),
                        )
                    }
                    field()
                },
            )
        }
        BottomActions {
            if (text.isNotBlank()) SendButton { onSend(text) }
        }
    }
}

/** A full-screen list to choose one of [options]; the current one is highlighted. */
@Composable
internal fun Picker(
    title: String,
    options: List<Choice>,
    selected: String?,
    media: MediaFetcher?,
    onPick: (Choice) -> Unit,
) {
    val list = rememberScalingLazyListState(initialCenterItemIndex = 0)
    ScreenScaffold(scrollState = list) { padding ->
        ScalingLazyColumn(
            state = list, modifier = Modifier.fillMaxSize(), contentPadding = padding.withScrollClearance(),
            autoCentering = null, verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            item { WatchTitle(title) }
            items(options) { option ->
                androidx.wear.compose.material3.Button(
                    label = { androidx.wear.compose.material3.Text(option.name, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                    icon = { Face(option, media) },
                    onClick = { onPick(option) },
                    colors = if (option.id == selected) androidx.wear.compose.material3.ButtonDefaults.buttonColors()
                        else androidx.wear.compose.material3.ButtonDefaults.filledTonalButtonColors(),
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        }
    }
}

@Composable
private fun Bubble(line: Line, inset: androidx.compose.ui.unit.Dp, media: MediaFetcher?, onView: (String) -> Unit, actions: () -> Unit) {
    Row(
        horizontalArrangement = if (line.mine) Arrangement.End else Arrangement.Start,
        modifier = Modifier.fillMaxWidth().padding(horizontal = inset),
    ) {
        Column(
            verticalArrangement = Arrangement.spacedBy(4.dp),
            modifier = Modifier.combinedClickable(onLongClickLabel = "React or reply", onLongClick = actions, onClick = {}),
            horizontalAlignment = if (line.mine) Alignment.End else Alignment.Start,
        ) {
            for (item in line.media) Thumbnail(item, media, onView, actions)
            if (line.text.isNotEmpty()) {
                val fill = if (line.mine) LocalOutgoing.current else MaterialTheme.colors.surface
                // Match the phone's 4.5:1 contrast threshold.
                val ink = if (1.05f / (fill.luminance() + 0.05f) >= 4.5f) Color.White else Color.Black
                Text(
                    text = remember(line.text) { markdown(line.text) },
                    style = androidx.wear.compose.material3.MaterialTheme.typography.bodyLarge,
                    color = ink,
                    modifier = Modifier
                        .background(
                            fill,
                            RoundedCornerShape(16.dp),
                        )
                        .padding(horizontal = 12.dp, vertical = 10.dp)
                        .semantics(mergeDescendants = true) {
                            contentDescription = (if (line.mine) "You: " else "Agent: ") + line.text
                        },
                )
            }
        }
    }
}

/** Loads [url] off the main thread, scaled down to what a watch can show. */
@Composable
internal fun rememberPicture(url: String?, media: MediaFetcher?, maxSide: Int): State<ImageBitmap?> =
    produceState<ImageBitmap?>(initialValue = null, url, media) {
        value = if (url == null || media == null) null else withContext(Dispatchers.IO) {
            pictures.get(url) ?: media.fetch(url)?.let { decode(it, maxSide) }?.also { pictures.put(url, it) }
        }
    }

// A few recent pictures, so scrolling back does not download them again.
private val pictures = object : LruCache<String, ImageBitmap>(16 * 1024 * 1024) {
    override fun sizeOf(key: String, value: ImageBitmap) = value.width * value.height * 4
}

internal fun decode(bytes: ByteArray, maxSide: Int): ImageBitmap? {
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
    var sample = 1
    while (maxOf(bounds.outWidth, bounds.outHeight) / (sample * 2) >= maxSide) sample *= 2
    return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, BitmapFactory.Options().apply { inSampleSize = sample })
        ?.asImageBitmap()
}

/** A picture in the conversation, or a video's preview frame with its length. */
@Composable
private fun Thumbnail(item: Attachment, media: MediaFetcher?, onView: (String) -> Unit, actions: () -> Unit) {
    val picture by rememberPicture(item.preview, media, maxSide = 320)
    Box(
        contentAlignment = Alignment.Center,
        modifier = Modifier
            .size(width = 120.dp, height = 90.dp)
            .clip(RoundedCornerShape(12.dp))
            .background(MaterialTheme.colors.surface)
            // A video is for the phone; the watch shows only that one arrived.
            .combinedClickable(onLongClick = actions, onLongClickLabel = "React or reply") { if (!item.video) onView(item.url) }
            .semantics { contentDescription = if (item.video) "Video" else "Picture" },
    ) {
        picture?.let {
            Image(bitmap = it, contentDescription = null, contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize())
        }
        if (item.video) {
            val length = item.durationSeconds?.let { "  %d:%02d".format(it / 60, it % 60) }.orEmpty()
            Text(
                text = "▶$length",
                style = MaterialTheme.typography.caption1,
                color = Color.White,
                modifier = Modifier
                    .background(Color.Black.copy(alpha = 0.6f), CircleShape)
                    .padding(horizontal = 8.dp, vertical = 3.dp),
            )
        }
    }
}

/** One picture, as large as the screen allows. Tap to go back. */
@Composable
internal fun FullImage(url: String?, media: MediaFetcher?, onClose: () -> Unit) {
    val picture by rememberPicture(url, media, maxSide = 1024)
    Box(
        contentAlignment = Alignment.Center,
        modifier = Modifier.fillMaxSize().background(Color.Black).clickable(onClickLabel = "Close", onClick = onClose),
    ) {
        val shown = picture
        if (shown == null) {
            Text("Loading…", color = MaterialTheme.colors.onSurfaceVariant)
        } else {
            Image(bitmap = shown, contentDescription = "Picture", contentScale = ContentScale.Fit, modifier = Modifier.fillMaxSize())
        }
    }
}
