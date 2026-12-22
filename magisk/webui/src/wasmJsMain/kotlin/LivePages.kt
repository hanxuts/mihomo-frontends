package mihomo

import androidx.compose.foundation.background
import androidx.compose.foundation.Image
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.toComposeImageBitmap
import androidx.compose.ui.layout.ContentScale
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlin.io.encoding.Base64
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.size
import kotlin.math.roundToLong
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
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlinx.coroutines.delay
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import top.yukonga.miuix.kmp.basic.BasicComponent
import top.yukonga.miuix.kmp.basic.BasicComponentDefaults
import top.yukonga.miuix.kmp.basic.ButtonDefaults
import top.yukonga.miuix.kmp.basic.Card
import top.yukonga.miuix.kmp.basic.CardDefaults
import top.yukonga.miuix.kmp.basic.CircularProgressIndicator
import top.yukonga.miuix.kmp.basic.Icon
import top.yukonga.miuix.kmp.basic.Text
import top.yukonga.miuix.kmp.basic.TextButton
import top.yukonga.miuix.kmp.icon.MiuixIcons
import top.yukonga.miuix.kmp.icon.extended.ChevronForward
import top.yukonga.miuix.kmp.icon.extended.Delete
import top.yukonga.miuix.kmp.icon.extended.Info
import top.yukonga.miuix.kmp.icon.extended.Ok
import top.yukonga.miuix.kmp.icon.extended.Report
import top.yukonga.miuix.kmp.icon.extended.Link
import top.yukonga.miuix.kmp.icon.extended.Notes
import top.yukonga.miuix.kmp.icon.extended.Pause
import top.yukonga.miuix.kmp.icon.extended.Play
import top.yukonga.miuix.kmp.icon.extended.Refresh
import top.yukonga.miuix.kmp.icon.extended.Settings
import top.yukonga.miuix.kmp.icon.extended.Tune
import top.yukonga.miuix.kmp.theme.MiuixTheme

private val GROUP_TYPES = setOf("Selector", "URLTest", "Fallback", "Smart", "LoadBalance")
private const val PROXY_CHUNK = 24

/**
 * 代理：遵循 Miuix 卡片列表——每个策略组一张卡片（图标、类型、当前节点、延迟），
 * 点按展开节点列表（BasicComponent 行，与设置/设备页一致），点节点切换，点延迟单独测速；
 * 配置里 hidden: true 的组不显示。
 */
@Composable
fun ProxiesPage(onBack: (() -> Unit)?) {
    val state = LiveProxies
    var expanded by remember { mutableStateOf<Set<String>>(emptySet()) }
    val active = LocalPageActive.current
    LaunchedEffect(active) { if (active && state.stale) liveRead("读取代理组中…") { state.load() } }
    Page(title = "代理", navigationIcon = { if (onBack != null) BackIcon(onBack) }, actions = {
        BarAction(MiuixIcons.Regular.Refresh, "刷新", enabled = liveIdle) { state.refresh() }
    }) {
        banner(if (!liveIdle) liveActivity else "", BannerKind.Progress, "activity")
        banner(state.error.ifEmpty { state.feedback.error }, BannerKind.Error, "error")
        if (state.groups != null) banner(when {
            state.loading -> "刷新中 · 显示上次快照"
            state.stale -> "快照已过期 · 请刷新后操作"
            else -> ""
        }, BannerKind.Info, "snapshot")
        val groups = state.groups?.filter { !it.hidden }
        if (groups != null && groups.isEmpty()) item(key = "empty") { EmptyState(MiuixIcons.Regular.Tune, "没有策略组，请先启动服务") }
        for (group in groups.orEmpty()) {
            val open = group.key in expanded
            item(key = "group:${group.key}") {
                Card(Modifier.padding(horizontal = 12.dp).padding(bottom = 12.dp).fillMaxWidth()) {
                    ProxyGroupHeader(group, open) { expanded = if (open) expanded - group.key else expanded + group.key }
                }
            }
            if (open) {
                if (!group.selectable) item(key = "hint:${group.key}") { Caption("该组由内核自动选择，不能手动切换") }
                // 节点可能有上百个：像规则页一样按块放进懒加载列表，展开时不用一次组合全部行
                val chunks = group.options.chunked(PROXY_CHUNK)
                items(chunks.size, key = { "nodes:${group.key}:$it" }) { index ->
                    Card(Modifier.padding(horizontal = 12.dp).padding(bottom = 12.dp).fillMaxWidth()) {
                        for (name in chunks[index]) ProxyNodeRow(group, name)
                    }
                }
                item(key = "actions:${group.key}") { ProxyGroupActions(group) }
            }
        }
    }
    WeightsSheet()
}

private val WEIGHT_RANKS = mapOf("MostUsed" to "常用", "OccasionalUsed" to "偶尔", "RarelyUsed" to "很少")

/** Smart 组的节点权重：节点名、使用频率、权重值，底部权重条按组内最大值归一；行与设置页一致用 BasicComponent。 */
@Composable
private fun WeightsSheet() {
    val state = LiveProxies
    var title by remember { mutableStateOf("") }
    state.weightsOf?.let { title = "$it · Smart 权重" }
    Sheet(show = state.weightsOf != null, title = title, onDismissRequest = { state.hideWeights() }) {
        val list = state.weights
        Column(Modifier.fillMaxWidth().padding(bottom = 16.dp)) {
            when {
                state.weightsError.isNotEmpty() -> EmptyState(MiuixIcons.Regular.Info, state.weightsError)
                list == null -> Box(Modifier.fillMaxWidth().padding(vertical = 32.dp), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
                list.isEmpty() -> EmptyState(MiuixIcons.Regular.Info, "暂无权重数据")
                else -> {
                    val max = list.maxOf { it.weight }.takeIf { it > 0 } ?: 1.0
                    Card(colors = CardDefaults.defaultColors(color = MiuixTheme.colorScheme.secondaryContainer), modifier = Modifier.fillMaxWidth()) {
                        LazyColumn(Modifier.fillMaxWidth().heightIn(max = 480.dp)) {
                            items(list, key = { it.name }) { w -> WeightRow(w, max) }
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
            Text(formatWeight(w.weight), fontSize = 14.sp, fontWeight = FontWeight.Medium, color = MiuixTheme.colorScheme.onSurface)
        },
        bottomAction = {
            Box(Modifier.fillMaxWidth().height(6.dp).clip(CircleShape).background(MiuixTheme.colorScheme.surfaceContainerHighest)) {
                Box(Modifier.fillMaxWidth(fraction).height(6.dp).clip(CircleShape).background(MiuixTheme.colorScheme.primary))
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
        Modifier.heightIn(min = 36.dp).defaultMinSize(minWidth = 60.dp)
            .clip(RoundedCornerShape(8.dp))
            .clickable(enabled = !testing) { state.testNode(name) }
            .padding(horizontal = 8.dp),
        contentAlignment = Alignment.Center,
    ) {
        if (testing) CircularProgressIndicator(size = 14.dp, strokeWidth = 1.5.dp)
        else Text(delayText(delay), fontSize = 14.sp, fontWeight = FontWeight.Medium, color = delayColor(delay), maxLines = 1, softWrap = false)
    }
}

@Composable
private fun ProxyGroupHeader(group: LiveProxyGroup, open: Boolean, onToggle: () -> Unit) {
    BasicComponent(
        title = group.name,
        summary = listOf(groupLabel(group.type), group.selected.ifEmpty { "未选择" }).joinToString(" · "),
        startAction = { Box(Modifier.padding(end = 12.dp)) { GroupIcon(group.icon, group.name, 36.dp) } },
        endActions = {
            Row(verticalAlignment = Alignment.CenterVertically) {
                if (group.selected.isNotEmpty()) DelayText(group.selected)
                Icon(
                    MiuixIcons.Regular.ChevronForward,
                    contentDescription = if (open) "收起 ${group.name}" else "展开 ${group.name}",
                    tint = Tone.muted,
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
    BasicComponent(
        title = name,
        titleColor = BasicComponentDefaults.titleColor(
            color = if (selected) MiuixTheme.colorScheme.primary else MiuixTheme.colorScheme.onSurface,
        ),
        summary = subtitle.ifEmpty { null },
        startAction = { Box(Modifier.padding(end = 12.dp)) { GroupIcon(node?.icon.orEmpty(), name, 32.dp) } },
        endActions = {
            Row(verticalAlignment = Alignment.CenterVertically) {
                DelayText(name)
                if (selected) Icon(
                    MiuixIcons.Regular.Ok,
                    contentDescription = "当前节点",
                    tint = MiuixTheme.colorScheme.primary,
                    modifier = Modifier.padding(start = 2.dp).size(20.dp),
                )
            }
        },
        onClick = if (canSelect) ({ state.select(group, name) }) else null,
    )
}

/** 展开后的组操作：圆角卡片外的文字按钮行，与首页「停止 / 重启 / 切换节点」一致。 */
@Composable
private fun ProxyGroupActions(group: LiveProxyGroup) {
    val state = LiveProxies
    val testing = group.key in state.testing
    Row(
        Modifier.padding(horizontal = 12.dp).padding(bottom = 12.dp).fillMaxWidth(),
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        TextButton(
            text = if (testing) "测速中…" else "组测速",
            onClick = { state.test(group) },
            enabled = !testing,
            modifier = Modifier.weight(1f),
            colors = ButtonDefaults.textButtonColorsPrimary(),
        )
        if (group.type == "Smart") {
            TextButton(text = "权重", onClick = { state.showWeights(group) }, modifier = Modifier.weight(1f))
        }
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
internal fun GroupIcon(url: String, name: String, size: androidx.compose.ui.unit.Dp = 36.dp) {
    val modifier = Modifier.size(size).clip(RoundedCornerShape(8.dp))
    if (url.isEmpty()) {
        Box(modifier.background(MiuixTheme.colorScheme.secondaryContainer), contentAlignment = Alignment.Center) {
            Text(iconInitial(name), color = MiuixTheme.colorScheme.primary, fontWeight = FontWeight.Bold)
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
        Box(modifier.background(MiuixTheme.colorScheme.secondaryContainer), contentAlignment = Alignment.Center) {
            Text(iconInitial(name), color = MiuixTheme.colorScheme.primary, fontWeight = FontWeight.Bold)
        }
    }
}

/** 连接：搜索 + 列表，点按查看详情并可断开；5 秒自动刷新。 */
@Composable
fun ConnectionsPage(onBack: () -> Unit) {
    val state = LiveConnections
    var query by remember { mutableStateOf("") }
    var detail by remember { mutableStateOf<LiveConnection?>(null) }
    var detailVisible by remember { mutableStateOf(false) }
    var confirmAll by remember { mutableStateOf(false) }
    LaunchedEffect(Unit) {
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
        navigationIcon = { BackIcon(onBack) },
        actions = {
            BarAction(MiuixIcons.Regular.Refresh, "刷新连接", enabled = liveIdle) { state.refresh() }
            BarAction(MiuixIcons.Regular.Delete, "断开全部", enabled = state.writable && connections.isNotEmpty()) { confirmAll = true }
        },
    ) {
        item(key = "search") {
            Box(Modifier.padding(horizontal = 12.dp).padding(bottom = 12.dp)) {
                InputField("搜索域名、节点或应用", query) { query = it }
            }
        }
        banner(state.error.ifEmpty { state.feedback.error }, BannerKind.Error, "error")
        banner(state.feedback.message, BannerKind.Success, "message")
        if (state.connections != null) banner(when {
            state.loading -> "刷新中 · 显示上次快照"
            state.stale -> "快照已过期 · 请刷新后操作"
            else -> ""
        }, BannerKind.Info, "snapshot")
        if (state.connections != null && filtered.isEmpty()) item(key = "empty") { EmptyState(MiuixIcons.Regular.Link, "没有连接") }
        items(filtered, key = { "connection:${it.key}" }) { connection ->
            Card(Modifier.padding(horizontal = 12.dp).padding(bottom = 12.dp).fillMaxWidth()) {
                val value = connection.value
                BasicComponent(
                    title = connectionTitle(value),
                    summary = listOf(connectionProcess(value), connectionChain(value)).filter { it.isNotEmpty() }.joinToString(" · "),
                    onClick = { detail = connection; detailVisible = true },
                    endActions = { Text("" + formatBytes(value.string("download").toDoubleOrNull()), fontSize = 12.sp, color = Tone.muted) },
                )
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
            Column(Modifier.fillMaxWidth().padding(bottom = 16.dp)) {
                Card(colors = CardDefaults.defaultColors(color = MiuixTheme.colorScheme.secondaryContainer)) {
                    for ((label, text) in listOf(
                        "目标" to connectionTitle(value),
                        "链路" to connectionChain(value),
                        "规则" to listOf(value.string("rule"), value.string("rulePayload")).filter { it.isNotEmpty() }.joinToString(" · "),
                        "应用" to connectionProcess(value),
                        "来源" to listOf(metadata?.string("sourceIP").orEmpty(), metadata?.string("sourcePort").orEmpty())
                            .filter { it.isNotEmpty() }.joinToString(":"),
                        "流量" to "上传 ${formatBytes(value.string("upload").toDoubleOrNull())}  下载 ${formatBytes(value.string("download").toDoubleOrNull())}",
                    )) if (text.isNotEmpty()) InfoRow(label, text)
                }
                Spacer(Modifier.height(12.dp))
                TextButton("断开此连接", onClick = { detailVisible = false; state.close(value.string("id")) }, enabled = state.writable && value.string("id").isNotBlank(),
                    modifier = Modifier.fillMaxWidth(), colors = ButtonDefaults.textButtonColors(textColor = MiuixTheme.colorScheme.error))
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
