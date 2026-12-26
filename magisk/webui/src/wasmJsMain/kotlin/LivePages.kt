package mihomo

import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.toComposeImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import io.github.suqi8.coui.kmp.basic.BasicComponent
import io.github.suqi8.coui.kmp.basic.BasicComponentDefaults
import io.github.suqi8.coui.kmp.basic.ButtonDefaults
import io.github.suqi8.coui.kmp.basic.Card
import io.github.suqi8.coui.kmp.basic.CardDefaults
import io.github.suqi8.coui.kmp.basic.CardListGroup
import io.github.suqi8.coui.kmp.basic.CircularProgressIndicator
import io.github.suqi8.coui.kmp.basic.Icon
import io.github.suqi8.coui.kmp.basic.Text
import io.github.suqi8.coui.kmp.basic.TextButton
import io.github.suqi8.coui.kmp.icon.COUIIcons
import io.github.suqi8.coui.kmp.icon.extended.ChevronForward
import io.github.suqi8.coui.kmp.icon.extended.Delete
import io.github.suqi8.coui.kmp.icon.extended.Info
import io.github.suqi8.coui.kmp.icon.extended.Layers
import io.github.suqi8.coui.kmp.icon.extended.Link
import io.github.suqi8.coui.kmp.icon.extended.Ok
import io.github.suqi8.coui.kmp.icon.extended.Refresh
import io.github.suqi8.coui.kmp.theme.COUITheme
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlin.io.encoding.Base64
import kotlin.math.roundToLong

private val GROUP_TYPES = setOf("Selector", "URLTest", "Fallback", "Smart", "LoadBalance")
private const val PROXY_CHUNK = 24
private const val WEIGHT_CHUNK = 24

/**
 * 代理：遵循 COUI 偏好列表——每个策略组一张偏好行卡片（图标、类型、当前节点、延迟），
 * 点按展开节点列表（CardListGroup 节点块，每 24 个一张卡），点节点切换，点延迟单独测速；
 * 配置里 hidden: true 的组不显示。
 */
@Composable
fun ProxiesPage(onBack: (() -> Unit)?) {
    val state = LiveProxies
    var expanded by remember { mutableStateOf<Set<String>>(emptySet()) }
    val active = LocalPageActive.current
    LaunchedEffect(active) { if (active && state.stale) liveRead("读取代理组中…") { state.load() } }
    Page(title = "代理", navigationIcon = { if (onBack != null) BackIcon(onBack) }, actions = {
        BarAction(COUIIcons.Refresh, "刷新", enabled = liveIdle) { state.refresh() }
    }) {
        banner(if (!liveIdle) liveActivity else "", BannerKind.Progress, "activity")
        banner(state.error.ifEmpty { state.feedback.error }, BannerKind.Error, "error")
        if (state.groups != null) banner(when {
            state.loading -> "刷新中 · 显示上次快照"
            state.stale -> "快照已过期 · 请刷新后操作"
            else -> ""
        }, BannerKind.Info, "snapshot")
        val groups = state.groups?.filter { !it.hidden }
        if (groups != null && groups.isEmpty()) item(key = "empty") { EmptyState(COUIIcons.Layers, "没有策略组，请先启动服务") }
        for (group in groups.orEmpty()) {
            val open = group.key in expanded
            item(key = "group:${group.key}") {
                Card(Modifier.padding(horizontal = 16.dp).padding(bottom = 16.dp).fillMaxWidth()) {
                    CardListGroup {
                        item { ProxyGroupHeader(group, open) { expanded = if (open) expanded - group.key else expanded + group.key } }
                    }
                }
            }
            if (open) {
                if (!group.selectable) item(key = "hint:${group.key}") { Caption("该组由内核自动选择，不能手动切换") }
                // 节点可能有上百个：每 24 个一张 CardListGroup 卡，放进懒加载列表，展开时不用一次组合全部行
                val chunks = group.options.chunked(PROXY_CHUNK)
                items(chunks.size, key = { "nodes:${group.key}:$it" }) { index ->
                    Card(Modifier.padding(horizontal = 16.dp).padding(bottom = 16.dp).fillMaxWidth()) {
                        CardListGroup {
                            for (name in chunks[index]) {
                                item(key = name) { ProxyNodeRow(group, name) }
                            }
                        }
                    }
                }
                item(key = "actions:${group.key}") { ProxyGroupActions(group) }
            }
        }
    }
    WeightsSheet()
}

private val WEIGHT_RANKS = mapOf("MostUsed" to "常用", "OccasionalUsed" to "偶尔", "RarelyUsed" to "很少")

/** Smart 组的节点权重：节点名、使用频率、权重值，底部权重条按组内最大值归一；偏好行放在 container4 内嵌卡里。 */
@Composable
private fun WeightsSheet() {
    val state = LiveProxies
    val title = state.weightsOf?.let { "$it · Smart 权重" }.orEmpty()
    Sheet(show = state.weightsOf != null, title = title, onDismissRequest = { state.hideWeights() }) {
        val list = state.weights
        Column(Modifier.fillMaxWidth().padding(bottom = 16.dp)) {
            when {
                state.weightsError.isNotEmpty() -> EmptyState(COUIIcons.Info, state.weightsError)
                list == null -> Box(Modifier.fillMaxWidth().padding(vertical = 32.dp), contentAlignment = Alignment.Center) {
                    CircularProgressIndicator()
                }
                list.isEmpty() -> EmptyState(COUIIcons.Info, "暂无权重数据")
                else -> {
                    val max = list.maxOf { it.weight }.takeIf { it > 0 } ?: 1.0
                    LazyColumn(
                        Modifier.fillMaxWidth().heightIn(max = 480.dp),
                        verticalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        val chunks = list.chunked(WEIGHT_CHUNK)
                        items(chunks.size, key = { "weights:$it" }) { index ->
                            Card(
                                Modifier.fillMaxWidth(),
                                colors = CardDefaults.defaultColors(color = COUITheme.colorScheme.container4),
                            ) {
                                CardListGroup {
                                    for (w in chunks[index]) item(key = w.name) { WeightRow(w, max) }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun WeightRow(w: LiveWeight, max: Double) {
    val fraction = (w.weight / max).toFloat().coerceIn(0f, 1f)
    BasicComponent(
        title = w.name,
        summary = "使用频率：" + (WEIGHT_RANKS[w.rank] ?: w.rank.ifEmpty { "-" }),
        endActions = {
            Text(formatWeight(w.weight), style = COUITheme.textStyles.bodyM, fontWeight = FontWeight.Medium,
                color = COUITheme.colorScheme.labelPrimary)
        },
        bottomAction = {
            Box(Modifier.fillMaxWidth().height(6.dp).clip(CircleShape).background(COUITheme.colorScheme.container12)) {
                Box(Modifier.fillMaxWidth(fraction).height(6.dp).clip(CircleShape).background(COUITheme.colorScheme.primary))
            }
        },
    )
}

private fun formatWeight(value: Double): String =
    ((value * 10).roundToLong() / 10.0).let { if (it % 1.0 == 0.0) it.toLong().toString() else it.toString() }

@Composable
private fun delayColor(delay: Int?): Color = when {
    delay == null -> Tone.muted
    delay <= 0 -> Tone.danger
    delay < 300 -> Tone.success
    delay < 800 -> Tone.warning
    else -> Tone.danger
}

private fun delayText(delay: Int?): String = when {
    delay == null -> "测速"
    delay <= 0 -> "超时"
    else -> "$delay ms"
}

private fun groupLabel(type: String): String = when (type) {
    "Selector" -> "手动"
    "URLTest" -> "自动"
    "Fallback" -> "故障转移"
    "Smart" -> "智能"
    "LoadBalance" -> "负载均衡"
    else -> type
}

/** 延迟显示与单节点测速入口：点按测速；固定最小尺寸，测速时换成转圈，行高不跳。 */
@Composable
private fun DelayText(name: String) {
    val state = LiveProxies
    val delay = state.delays[name]
    val testing = name in state.testing
    Box(
        Modifier.heightIn(min = 36.dp).widthIn(min = 60.dp)
            .clip(RoundedCornerShape(8.dp))
            .clickable(enabled = !testing, role = Role.Button, onClickLabel = "测速 $name") { state.testNode(name) }
            .padding(horizontal = 8.dp),
        contentAlignment = Alignment.Center,
    ) {
        if (testing) CircularProgressIndicator(size = 14.dp, strokeWidth = 1.5.dp)
        else Text(delayText(delay), style = COUITheme.textStyles.bodyM, fontWeight = FontWeight.Medium,
            color = delayColor(delay), maxLines = 1, softWrap = false)
    }
}

@Composable
private fun ProxyGroupHeader(group: LiveProxyGroup, open: Boolean, onToggle: () -> Unit) {
    BasicComponent(
        title = group.name,
        summary = listOf(groupLabel(group.type), group.selected.ifEmpty { "未选择" }).joinToString(" · "),
        startAction = { GroupIcon(group.icon, group.name, 36.dp) },
        endActions = {
            Row(verticalAlignment = Alignment.CenterVertically) {
                if (group.selected.isNotEmpty()) DelayText(group.selected)
                Icon(
                    COUIIcons.ChevronForward,
                    contentDescription = if (open) "收起 ${group.name}" else "展开 ${group.name}",
                    tint = COUITheme.colorScheme.labelSecondaryVariant,
                    modifier = Modifier.padding(start = 2.dp).size(20.dp).rotate(if (open) -90f else 90f),
                )
            }
        },
        onClick = onToggle,
    )
}

@Composable
private fun ProxyNodeRow(group: LiveProxyGroup, name: String) {
    val state = LiveProxies
    val selected = name == group.selected
    val node = state.nodes[name]
    val subtitle = when {
        node == null -> ""
        node.type in GROUP_TYPES -> "策略组"
        else -> node.type + if (node.udp) " · UDP" else ""
    }
    val canSelect = group.selectable && state.writable && !selected
    val colors = COUITheme.colorScheme
    BasicComponent(
        title = name,
        titleColor = BasicComponentDefaults.titleColor(color = if (selected) colors.primaryText else colors.labelPrimary),
        summary = subtitle.ifEmpty { null },
        startAction = { GroupIcon(node?.icon.orEmpty(), name, 32.dp) },
        endActions = {
            Row(verticalAlignment = Alignment.CenterVertically) {
                DelayText(name)
                if (selected) Icon(
                    COUIIcons.Ok,
                    contentDescription = "当前节点",
                    tint = colors.primaryText,
                    modifier = Modifier.padding(start = 2.dp).size(20.dp),
                )
            }
        },
        selected = selected,
        onClick = if (canSelect) ({ state.select(group, name) }) else null,
    )
}

/** 展开后的组操作：卡片外的次/主胶囊按钮行。 */
@Composable
private fun ProxyGroupActions(group: LiveProxyGroup) {
    val state = LiveProxies
    val testing = group.key in state.testing
    Row(
        Modifier.padding(horizontal = 16.dp).padding(bottom = 16.dp).fillMaxWidth(),
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        ActionButton(if (testing) "测速中…" else "组测速", primary = true, enabled = !testing) { state.test(group) }
        if (group.type == "Smart") ActionButton("权重") { state.showWeights(group) }
    }
}

/** 策略组图标：配置里的 icon（http(s) 或 data: 链接），PNG/JPEG/WebP 由 Skia 解码，SVG 用 SVGDOM 栅格化。 */
private class GroupIconState {
    var bitmap by mutableStateOf<ImageBitmap?>(null)
    var loaded = false
}

private val groupIcons = linkedMapOf<String, GroupIconState>()
private val groupIconLoads = Semaphore(3)

private fun decodeIcon(uri: String): ImageBitmap? {
    if (!uri.startsWith("data:image/") || !uri.contains(";base64,")) return null
    val bytes = Base64.decode(uri.substringAfter(";base64,"))
    if (uri.startsWith("data:image/svg")) {
        val data = org.jetbrains.skia.Data.makeFromBytes(bytes)
        try {
            val dom = org.jetbrains.skia.svg.SVGDOM(data)
            try {
                val size = 96
                dom.setContainerSize(size.toFloat(), size.toFloat())
                val surface = org.jetbrains.skia.Surface.makeRasterN32Premul(size, size)
                try {
                    dom.render(surface.canvas)
                    return surface.makeImageSnapshot().toComposeImageBitmap()
                } finally { surface.close() }
            } finally { dom.close() }
        } finally { data.close() }
    }
    return org.jetbrains.skia.Image.makeFromEncoded(bytes).toComposeImageBitmap()
}

/** 图标占位字：跳过 `[` 等前缀符号，取名称里第一个字母或数字（中文即首字）。 */
private fun iconInitial(name: String): String =
    name.firstOrNull { it.isLetterOrDigit() }?.toString()?.uppercase() ?: name.take(1).ifEmpty { "?" }

/** 策略组 / 节点图标：经 bridge 下载并缓存；没有或加载失败时显示名称首字（策略组编辑列表也用）。 */
@Composable
internal fun GroupIcon(url: String, name: String, size: Dp = 36.dp) {
    val modifier = Modifier.size(size).clip(RoundedCornerShape(8.dp))
    val colors = COUITheme.colorScheme
    if (url.isEmpty()) {
        Box(modifier.background(colors.containerThemeHalftone), contentAlignment = Alignment.Center) {
            Text(iconInitial(name), color = colors.primaryText, fontWeight = FontWeight.Bold)
        }
        return
    }
    val state = remember(url) {
        groupIcons.remove(url)?.also { groupIcons[url] = it } ?: GroupIconState().also {
            groupIcons[url] = it
            if (groupIcons.size > 96) groupIcons.remove(groupIcons.keys.first())
        }
    }
    LaunchedEffect(url) {
        if (state.loaded) return@LaunchedEffect
        groupIconLoads.withPermit {
            if (state.loaded) return@withPermit
            try {
                state.bitmap = decodeIcon(request("proxyIcon", json("url" to url)).string("icon"))
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Throwable) {
            }
            state.loaded = true
        }
    }
    val bitmap = state.bitmap
    if (bitmap != null) {
        Image(bitmap, name, modifier, contentScale = ContentScale.Fit)
    } else {
        Box(modifier.background(colors.containerThemeHalftone), contentAlignment = Alignment.Center) {
            Text(iconInitial(name), color = colors.primaryText, fontWeight = FontWeight.Bold)
        }
    }
}

/** 连接：搜索 + 列表，点按查看详情并可断开；5 秒自动刷新。 */
@Composable
fun ConnectionsPage(onBack: (() -> Unit)?) {
    val state = LiveConnections
    val active = LocalPageActive.current
    var query by remember { mutableStateOf("") }
    var detail by remember { mutableStateOf<LiveConnection?>(null) }
    var detailVisible by remember { mutableStateOf(false) }
    var confirmAll by remember { mutableStateOf(false) }
    LaunchedEffect(active) {
        if (!active) return@LaunchedEffect
        liveRead("读取连接中…") { state.load() }
        while (true) {
            delay(5000)
            awaitWebuiVisible()
            if (liveIdle && detail == null) liveRead("") { state.load() }
        }
    }
    val connections = state.connections.orEmpty()
    val filtered = remember(connections, query) {
        val needle = query.trim().lowercase()
        if (needle.isEmpty()) connections else connections.filter {
            connectionTitle(it.value).lowercase().contains(needle) || connectionChain(it.value).lowercase().contains(needle) ||
                connectionProcess(it.value).lowercase().contains(needle)
        }
    }
    Page(
        title = "连接",
        fullWidth = true,
        subtitle = state.total?.let { "共 $it 个 · 上传 ${formatBytes(state.upload)} 下载 ${formatBytes(state.download)}" } ?: "",
        navigationIcon = { if (onBack != null) BackIcon(onBack) },
        actions = {
            BarAction(COUIIcons.Refresh, "刷新连接", enabled = liveIdle) { state.refresh() }
            BarAction(COUIIcons.Delete, "断开全部", enabled = state.writable && connections.isNotEmpty()) { confirmAll = true }
        },
    ) {
        item(key = "search") {
            Box(Modifier.padding(horizontal = 16.dp).padding(bottom = 16.dp)) {
                InputField("搜索域名、节点或应用", query, search = true) { query = it }
            }
        }
        banner(state.error.ifEmpty { state.feedback.error }, BannerKind.Error, "error")
        banner(state.feedback.message, BannerKind.Success, "message")
        if (state.connections != null) banner(when {
            state.loading -> "刷新中 · 显示上次快照"
            state.stale -> "快照已过期 · 请刷新后操作"
            else -> ""
        }, BannerKind.Info, "snapshot")
        if (state.connections != null && filtered.isEmpty()) item(key = "empty") { EmptyState(COUIIcons.Link, "没有连接") }
        items(filtered, key = { "connection:${it.key}" }) { connection ->
            Card(Modifier.padding(horizontal = 16.dp).padding(bottom = 16.dp).fillMaxWidth()) {
                CardListGroup {
                    item {
                        val value = connection.value
                        BasicComponent(
                            title = connectionTitle(value),
                            summary = listOf(connectionProcess(value), connectionChain(value)).filter { it.isNotEmpty() }.joinToString(" · "),
                            onClick = { detail = connection; detailVisible = true },
                            endActions = {
                                Text(formatBytes(value.string("download").toDoubleOrNull()), style = COUITheme.textStyles.bodyS,
                                    color = Tone.muted, maxLines = 1)
                            },
                        )
                    }
                }
            }
        }
    }
    ConfirmDialog(show = confirmAll, title = "断开全部连接", summary = "正在进行的下载和通话会被中断。", confirm = "断开", danger = true,
        onDismiss = { confirmAll = false }) { confirmAll = false; state.close() }
    val shown = detail
    Sheet(show = detailVisible, title = "连接详情", onDismissRequest = { detailVisible = false }, onDismissFinished = { detail = null }) {
        if (shown != null) {
            val value = shown.value
            val metadata = value["metadata"] as? JsonObject
            val rows = listOf(
                "目标" to connectionTitle(value),
                "链路" to connectionChain(value),
                "规则" to listOf(value.string("rule"), value.string("rulePayload")).filter { it.isNotEmpty() }.joinToString(" · "),
                "应用" to connectionProcess(value),
                "来源" to listOf(metadata?.string("sourceIP").orEmpty(), metadata?.string("sourcePort").orEmpty())
                    .filter { it.isNotEmpty() }.joinToString(":"),
                "流量" to "上传 ${formatBytes(value.string("upload").toDoubleOrNull())}  下载 ${formatBytes(value.string("download").toDoubleOrNull())}",
            )
            Column(Modifier.fillMaxWidth().padding(bottom = 16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Card(Modifier.fillMaxWidth(), colors = CardDefaults.defaultColors(color = COUITheme.colorScheme.container4)) {
                    CardListGroup {
                        for ((label, text) in rows) {
                            if (text.isNotEmpty()) item(key = label) {
                                BasicComponent(title = label, summary = text)
                            }
                        }
                    }
                }
                TextButton(
                    text = "断开此连接",
                    onClick = { detailVisible = false; state.close(value.string("id")) },
                    enabled = state.writable && value.string("id").isNotBlank(),
                    modifier = Modifier.fillMaxWidth(),
                    colors = ButtonDefaults.textButtonColors(textColor = COUITheme.colorScheme.error),
                )
            }
        }
    }
}

private fun connectionTitle(value: JsonObject): String {
    val metadata = value["metadata"] as? JsonObject
    val host = metadata?.string("host").orEmpty().ifEmpty { metadata?.string("destinationIP").orEmpty() }
    val port = metadata?.string("destinationPort").orEmpty()
    val network = metadata?.string("network").orEmpty().uppercase()
    return listOf(if (port.isEmpty()) host else "$host:$port", network).filter { it.isNotEmpty() }.joinToString("  ").ifEmpty { "未知目标" }
}

private fun connectionProcess(value: JsonObject): String = (value["metadata"] as? JsonObject)?.string("process").orEmpty()

private fun connectionChain(value: JsonObject): String =
    (value["chains"] as? JsonArray)?.mapNotNull { (it as? kotlinx.serialization.json.JsonPrimitive)?.content }
        ?.asReversed()?.joinToString(" » ").orEmpty().ifEmpty { "DIRECT" }
