package xyz.block.buzz.wear

import android.content.Context
import android.graphics.*
import android.util.Base64
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.concurrent.futures.CallbackToFutureAdapter
import androidx.wear.protolayout.ActionBuilders.*
import androidx.wear.protolayout.DimensionBuilders.dp
import androidx.wear.protolayout.LayoutElementBuilders.*
import androidx.wear.protolayout.ModifiersBuilders.*
import androidx.wear.protolayout.ResourceBuilders.*
import androidx.wear.protolayout.ResourceBuilders.IMAGE_FORMAT_RGB_565
import androidx.wear.protolayout.TimelineBuilders.Timeline
import androidx.wear.protolayout.material3.*
import androidx.wear.protolayout.types.layoutString
import androidx.wear.protolayout.types.argb
import androidx.wear.tiles.RequestBuilders.*
import androidx.wear.tiles.TileBuilders.Tile
import androidx.wear.tiles.TileService
import xyz.block.buzz.wear.core.MediaFetcher
import org.json.JSONArray
import org.json.JSONObject
import java.nio.ByteBuffer

private const val SIDE = 112
private fun Context.tilePrefs() = getSharedPreferences("recent-dms", Context.MODE_PRIVATE)

private fun portrait(room: Choice, media: MediaFetcher?): String {
    val bitmap = Bitmap.createBitmap(SIDE, SIDE, Bitmap.Config.RGB_565)
    val canvas = Canvas(bitmap)
    canvas.drawColor(0xff323236.toInt())
    val url = room.picture?.substringBefore("#buzz-anim=")
    val photo = url?.let { media?.fetch(it) }?.let { decode(it, SIDE)?.asAndroidBitmap() }
    val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
    if (photo != null) {
        val cutout = room.picture != url || ("/avatars/" in url && "/poster/" in url)
        val d = minOf(photo.width, photo.height)
        val x = (photo.width-d)/2
        val y = (photo.height-d)/2
        canvas.drawBitmap(photo, Rect(x,y,x+d,y+d), if (cutout) Rect(12,12,SIDE-12,SIDE-12) else Rect(0,0,SIDE,SIDE), paint)
    } else {
        paint.color = Color.WHITE
        paint.textSize = 43f
        paint.textAlign = Paint.Align.CENTER
        val initials = room.name.trim().split(Regex("\\s+")).take(2).joinToString("") { it.take(1) }
        canvas.drawText(initials.uppercase(), SIDE/2f, SIDE/2f-(paint.ascent()+paint.descent())/2, paint)
    }
    // ProtoLayout only clips to circular arcs. Mask the corners against the black tile.
    if (room.isAgent) {
        val edge = SIDE.toFloat()
        val mid = edge / 2
        val outline = Path().apply {
            fillType = Path.FillType.EVEN_ODD
            addRect(0f, 0f, edge, edge, Path.Direction.CW)
            moveTo(mid, 0f)
            cubicTo(edge * .92f, 0f, edge, edge * .08f, edge, mid)
            cubicTo(edge, edge * .92f, edge * .92f, edge, mid, edge)
            cubicTo(edge * .08f, edge, 0f, edge * .92f, 0f, mid)
            cubicTo(0f, edge * .08f, edge * .08f, 0f, mid, 0f)
            close()
        }
        paint.color = Color.BLACK
        canvas.drawPath(outline, paint)
    }
    val bytes = ByteBuffer.allocate(bitmap.byteCount)
    bitmap.copyPixelsToBuffer(bytes)
    return Base64.encodeToString(bytes.array(), Base64.NO_WRAP)
}

internal fun Context.publishChats(rooms: List<Choice>, media: MediaFetcher?, valid: () -> Boolean) {
    val entries = JSONArray()
    rooms.filter { it.directPeer != null }.distinctBy { it.directPeer }.take(6).forEach {
        entries.put(JSONObject().put("id", it.id).put("name", it.name).put("agent", it.isAgent).put("image", portrait(it, media)))
    }
    val data = entries.toString()
    if (!valid() || tilePrefs().getString("data", null) == data) return
    tilePrefs().edit().putString("data", data).apply()
    TileService.getUpdater(this).requestUpdate(ChatsTile::class.java)
}

class ChatsTile : TileService() {
    private fun entries() = JSONArray(tilePrefs().getString("data", "[]")).let { a ->
        List(a.length()) { a.getJSONObject(it) }
    }

    private fun launch(id: String) = Clickable.Builder().setId("chat-$id").setOnClick(
        LaunchAction.Builder().setAndroidActivity(AndroidActivity.Builder()
            .setPackageName(packageName).setClassName(MainActivity::class.java.name)
            .addKeyToExtraMapping("tileChat", AndroidStringExtra.Builder().setValue(id).build())
            .build()).build()).build()

    override fun onTileRequest(requestParams: TileRequest) = CallbackToFutureAdapter.getFuture<Tile> { result ->
        val rooms = entries()
        val device = requestParams.deviceConfiguration
        val size = minOf((device.screenWidthDp * .75f - 8f) / 3, (device.screenHeightDp - 86f)/2)
        val layout = materialScope(this, device, allowDynamicTheme = false) {
            primaryLayout(
                mainSlot = {
                    if (rooms.isEmpty()) text("Open Messages to get started".layoutString)
                    else Column.Builder().apply {
                        rooms.chunked(3).forEachIndexed { i, group ->
                            if (i > 0) addContent(Spacer.Builder().setHeight(dp(4f)).build())
                            addContent(Row.Builder().apply {
                                group.forEachIndexed { j, room ->
                                    if (j > 0) addContent(Spacer.Builder().setWidth(dp(4f)).build())
                                    addContent(Image.Builder().setResourceId(room.getString("id"))
                                        .setWidth(dp(size)).setHeight(dp(size))
                                        .setModifiers(Modifiers.Builder().setClickable(launch(room.getString("id")))
                                            .setSemantics(Semantics.Builder().setContentDescription(room.getString("name")).build())
                                            .setBackground(Background.Builder().setCorner(Corner.Builder().setRadius(dp(if (room.optBoolean("agent")) 0f else size/2)).build()).build())
                                            .build()).build())
                                }
                            }.build())
                        }
                    }.build()
                },
                bottomSlot = { textEdgeButton(onClick = launch(""), colors = ButtonColors(containerColor = 0xff292929.toInt().argb, labelColor = Color.WHITE.argb)) { text("Messages".layoutString) } }
            )
        }
        result.set(Tile.Builder().setResourcesVersion(rooms.toString().hashCode().toString())
            .setTileTimeline(Timeline.fromLayoutElement(layout)).build())
    }

    override fun onTileResourcesRequest(requestParams: ResourcesRequest) =
        CallbackToFutureAdapter.getFuture<Resources> { result ->
            val resources = Resources.Builder().setVersion(requestParams.version)
            entries().forEach { room ->
                val image = InlineImageResource.Builder().setWidthPx(SIDE).setHeightPx(SIDE)
                    .setFormat(IMAGE_FORMAT_RGB_565).setData(Base64.decode(room.getString("image"), Base64.DEFAULT)).build()
                resources.addIdToImageMapping(room.getString("id"), ImageResource.Builder().setInlineResource(image).build())
            }
            result.set(resources.build())
        }
}
