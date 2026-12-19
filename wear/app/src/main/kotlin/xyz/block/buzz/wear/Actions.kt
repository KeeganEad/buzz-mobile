package xyz.block.buzz.wear

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.wear.compose.foundation.lazy.*
import androidx.wear.compose.material3.*
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONObject
import xyz.block.buzz.wear.core.MediaFetcher

private data class EmojiEntry(val glyph: String, val terms: String)

@Composable
private fun EmojiRow(glyphs: List<String>, pick: (String) -> Unit) {
    Row(horizontalArrangement = Arrangement.Center) {
        glyphs.forEach { glyph ->
            IconButton(onClick = { pick(glyph) }, modifier = Modifier.size(44.dp)) {
                Text(glyph, fontSize = 24.sp)
            }
        }
    }
}

@Composable
internal fun Reactions(quick: List<String>, pick: (String) -> Unit, more: () -> Unit, reply: () -> Unit) {
    val list = rememberScalingLazyListState(initialCenterItemIndex = 0)
    ScreenScaffold(scrollState = list) { padding ->
        ScalingLazyColumn(state = list, autoCentering = null, contentPadding = padding.withScrollClearance(),
            modifier = Modifier.fillMaxSize(), verticalArrangement = Arrangement.spacedBy(0.dp)) {
            item {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("React", style = MaterialTheme.typography.titleMedium)
                    IconButton(onClick = more, modifier = Modifier.semantics { contentDescription = "More emoji" }) {
                        Glyph(BuzzIcon.SmilePlus, color = Color.White)
                    }
                }
            }
            items(quick.chunked(3)) { EmojiRow(it, pick) }
            item {
                Button(onClick = reply, colors = ButtonDefaults.filledTonalButtonColors(),
                    modifier = Modifier.fillMaxWidth(.72f).height(44.dp)) { Text("Reply", modifier = Modifier.fillMaxWidth(), textAlign = TextAlign.Center) }
            }
        }
    }
}

@Composable
internal fun EmojiCatalog(query: String, search: () -> Unit, pick: (String) -> Unit) {
    val assets = LocalContext.current.assets
    val entries by produceState<List<EmojiEntry>?>(null) {
        value = withContext(Dispatchers.IO) {
            val data = assets.open("emoji-data.json").bufferedReader().use { JSONObject(it.readText()) }
            val categories = data.getJSONArray("categories")
            val emoji = data.getJSONObject("emoji")
            buildList {
                for (i in 0 until categories.length()) {
                    val ids = categories.getJSONObject(i).getJSONArray("emoji")
                    for (j in 0 until ids.length()) {
                        val id = ids.getString(j)
                        val entry = emoji.optJSONObject(id) ?: continue
                        val glyph = entry.getJSONArray("u").optString(0)
                        if (glyph.isNotBlank()) add(EmojiEntry(glyph, "$glyph $id " + entry.optString("n") + " " + entry.optJSONArray("k")))
                    }
                }
            }
        }
    }
    val rows = remember(entries, query) { entries?.filter { it.terms.contains(query.trim(), true) }?.chunked(3) }
    val list = rememberScalingLazyListState(initialCenterItemIndex = 0)
    ScreenScaffold(scrollState = list) { padding ->
        ScalingLazyColumn(state = list, autoCentering = null, contentPadding = padding.withScrollClearance(), modifier = Modifier.fillMaxSize()) {
            item { MenuRow(query.ifBlank { "Find emoji" }, BuzzIcon.Search, search) }
            if (rows == null) item { CircularProgressIndicator() }
            else if (rows.isEmpty()) item { Text("No matches") }
            else items(rows) { row -> EmojiRow(row.map { it.glyph }, pick) }
        }
    }
}

@Composable
internal fun People(people: List<Choice>, media: MediaFetcher?, query: String, search: () -> Unit, title: String = "People", pick: (Choice) -> Unit) {
    val list = rememberScalingLazyListState(initialCenterItemIndex = 0)
    val matches = people.filter { it.name.contains(query, true) }
    ScreenScaffold(scrollState = list) { padding ->
        ScalingLazyColumn(state = list, contentPadding = padding.withScrollClearance(), autoCentering = null, modifier = Modifier.fillMaxSize()) {
            item { WatchTitle(title) }
            item { MenuRow(query.ifBlank { "Search" }, BuzzIcon.Search, search) }
            if (matches.isEmpty()) item { Text(if (people.isEmpty()) "No other members" else "No matches") }
            items(matches) { person ->
                Button(onClick = { pick(person) }, modifier = Modifier.fillMaxWidth(),
                    colors = ButtonDefaults.filledTonalButtonColors(), icon = { Face(person, media) },
                    label = { Text(person.name, maxLines = 2) })
            }
        }
    }
}

@Composable
internal fun Profile(person: Choice, media: MediaFetcher?, canMessage: Boolean, message: () -> Unit) {
    val photo by rememberPicture(person.picture, media, 192)
    val tint = remember(photo) {
        photo?.let {
            val pixel = android.graphics.Bitmap.createScaledBitmap(it.asAndroidBitmap(), 1, 1, true).getPixel(0, 0)
            Color(pixel).copy(alpha = .55f)
        } ?: Color.DarkGray
    }
    val list = rememberScalingLazyListState(initialCenterItemIndex = 0)
    ScreenScaffold(scrollState = list, modifier = Modifier.background(Brush.verticalGradient(listOf(tint, Color.Black)))) { padding ->
        ScalingLazyColumn(state = list, contentPadding = padding.withScrollClearance(), autoCentering = null, modifier = Modifier.fillMaxSize(),
            verticalArrangement = Arrangement.spacedBy(6.dp, Alignment.CenterVertically)) {
            item { Face(person, media, if (canMessage) 74 else 96) }
            item { Text(person.name, textAlign = TextAlign.Center, style = MaterialTheme.typography.titleMedium) }
            if (canMessage) item { MenuRow("Message", BuzzIcon.Direct, message) }
        }
    }
}
