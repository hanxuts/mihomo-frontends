package mihomo

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.github.suqi8.coui.kmp.basic.BasicComponent
import io.github.suqi8.coui.kmp.basic.ButtonDefaults
import io.github.suqi8.coui.kmp.basic.COUIScrollBehavior
import io.github.suqi8.coui.kmp.basic.Card
import io.github.suqi8.coui.kmp.basic.CircularProgressIndicator
import io.github.suqi8.coui.kmp.basic.Icon
import io.github.suqi8.coui.kmp.basic.IconButton
import io.github.suqi8.coui.kmp.basic.Scaffold
import io.github.suqi8.coui.kmp.basic.SmallTopAppBar
import io.github.suqi8.coui.kmp.basic.Text
import io.github.suqi8.coui.kmp.basic.TextButton
import io.github.suqi8.coui.kmp.basic.TopAppBar
import io.github.suqi8.coui.kmp.icon.COUIIcons
import io.github.suqi8.coui.kmp.icon.extended.Back
import io.github.suqi8.coui.kmp.layout.DialogButtonBar
import io.github.suqi8.coui.kmp.layout.DialogButtonBarAction
import io.github.suqi8.coui.kmp.overlay.OverlayBottomSheet
import io.github.suqi8.coui.kmp.overlay.OverlayDialog
import io.github.suqi8.coui.kmp.preference.ArrowPreference
import io.github.suqi8.coui.kmp.preference.OverlayDropdownPreference
import io.github.suqi8.coui.kmp.preference.PreferenceCategory
import io.github.suqi8.coui.kmp.preference.SwitchPreference
import io.github.suqi8.coui.kmp.theme.COUITheme
import io.github.suqi8.coui.kmp.utils.overScrollVertical
import io.github.suqi8.coui.kmp.utils.rememberCOUIFlingBehavior

object Tone {
    val success: Color @Composable get() = COUITheme.colorScheme.success
    val warning: Color @Composable get() = COUITheme.colorScheme.orange
    val danger: Color @Composable get() = COUITheme.colorScheme.error
    val muted: Color @Composable get() = COUITheme.colorScheme.labelSecondaryVariant
}

internal val LocalTabBarInset = staticCompositionLocalOf { 0.dp }

/** 底部导航随纵向滚动自动隐藏/恢复：内容向下滚动时隐藏，向上滚动时显示。 */
internal class BottomBarState {
    var visible by mutableStateOf(true)
        private set
    private var movement = 0f

    fun reset() {
        visible = true
        movement = 0f
    }

    fun onUserScroll(deltaY: Float, threshold: Float) {
        if (deltaY == 0f) return
        movement = if (movement * deltaY < 0f) deltaY else movement + deltaY
        // 正 delta 为内容向下滚动（手指上滑 / 滚轮向下）：收起；负 delta 为向上滚动：恢复。
        if (movement >= threshold) {
            visible = false
            movement = 0f
        } else if (movement <= -threshold) {
            visible = true
            movement = 0f
        }
    }
}

internal val LocalBottomBarState = staticCompositionLocalOf<BottomBarState?> { null }
val LocalWideLayout = staticCompositionLocalOf { false }
val LocalPageWidth = staticCompositionLocalOf { 720.dp }
/** 当前页是否正显示在前台（分页器里常驻的其它标签为 false），页面据此决定何时刷新数据。 */
val LocalPageActive = compositionLocalOf { true }

/** 标准页面：大标题 + 折叠 + 回弹列表。 */
@Composable
fun Page(
    title: String,
    modifier: Modifier = Modifier,
    subtitle: String = "",
    navigationIcon: @Composable () -> Unit = {},
    actions: @Composable RowScope.() -> Unit = {},
    listState: LazyListState = rememberLazyListState(),
    bottomBar: (@Composable RowScope.() -> Unit)? = null,
    header: (@Composable () -> Unit)? = null,
    /** 表格、网格类页面用满桌面宽度；设置类列表最宽 960dp，避免一行拉得太长难以阅读。 */
    fullWidth: Boolean = false,
    content: LazyListScope.() -> Unit,
) {
    val wide = LocalWideLayout.current
    val behavior = if (wide) null else COUIScrollBehavior()
    val width = if (fullWidth) LocalPageWidth.current else LocalPageWidth.current.coerceAtMost(960.dp)
    val inset = LocalTabBarInset.current
    val bottomBarState = LocalBottomBarState.current
    val active = LocalPageActive.current
    val scrollThreshold = with(LocalDensity.current) { 64.dp.toPx() }
    LaunchedEffect(listState, active, bottomBarState, scrollThreshold) {
        if (!active || bottomBarState == null) return@LaunchedEffect
        var previousIndex = listState.firstVisibleItemIndex
        var previousOffset = listState.firstVisibleItemScrollOffset
        snapshotFlow { listState.firstVisibleItemIndex to listState.firstVisibleItemScrollOffset }.collect { (index, offset) ->
            if (index == previousIndex) {
                bottomBarState.onUserScroll((offset - previousOffset).toFloat(), scrollThreshold)
            } else {
                bottomBarState.onUserScroll(if (index > previousIndex) scrollThreshold else -scrollThreshold, scrollThreshold)
            }
            previousIndex = index
            previousOffset = offset
        }
    }
    val barColor = COUITheme.colorScheme.bottomBar
    Box(modifier.fillMaxSize(), contentAlignment = Alignment.TopCenter) {
        Scaffold(
            modifier = Modifier.widthIn(max = width).fillMaxSize(),
            // index.html 已在 Compose 视口外扣除 WebView 安全区。
            contentWindowInsets = WindowInsets(0, 0, 0, 0),
            topBar = {
                Column {
                    if (wide) {
                        SmallTopAppBar(title = title, subtitle = subtitle, navigationIcon = navigationIcon,
                            actions = actions, defaultWindowInsetsPadding = false)
                    } else {
                        TopAppBar(title = title, subtitle = subtitle, navigationIcon = navigationIcon,
                            actions = actions, scrollBehavior = behavior, defaultWindowInsetsPadding = false)
                    }
                    header?.invoke()
                }
            },
            bottomBar = {
                if (bottomBar != null) {
                    Row(Modifier.fillMaxWidth().padding(bottom = inset).background(barColor)
                        .padding(horizontal = 16.dp, vertical = 12.dp),
                        horizontalArrangement = Arrangement.spacedBy(12.dp), content = bottomBar)
                }
            },
        ) { padding ->
            LazyColumn(
                state = listState,
                modifier = Modifier.padding(padding).fillMaxSize().overScrollVertical()
                    .then(if (behavior == null) Modifier else Modifier.nestedScroll(behavior.nestedScrollConnection)),
                contentPadding = PaddingValues(top = 12.dp, bottom = 24.dp + if (bottomBar == null) inset else 0.dp),
                flingBehavior = rememberCOUIFlingBehavior(),
                content = content,
            )
        }
    }
}

@Composable
fun BackIcon(onBack: () -> Unit) {
    IconButton(onClick = onBack) {
        Icon(COUIIcons.Back, contentDescription = "返回", tint = COUITheme.colorScheme.labelPrimary)
    }
}

@Composable
fun BarAction(icon: ImageVector, description: String, enabled: Boolean = true, onClick: () -> Unit) {
    IconButton(onClick = onClick, enabled = enabled) {
        Icon(icon, contentDescription = description,
            tint = COUITheme.colorScheme.labelPrimary.copy(alpha = if (enabled) 1f else 0.4f))
    }
}

/** 分组标题与卡片分开作为列表项，表单与偏好行可共用一张卡。 */
fun LazyListScope.group(title: String?, key: String = title ?: "", content: @Composable ColumnScope.() -> Unit) {
    if (!title.isNullOrEmpty()) item(key = "title:$key") { PreferenceCategory(title = title) }
    item(key = "card:$key") {
        Card(Modifier.padding(horizontal = 16.dp).padding(bottom = 16.dp).fillMaxWidth()) { content() }
    }
}

fun LazyListScope.spacer(height: Dp = 12.dp, key: String? = null) {
    item(key = key) { Spacer(Modifier.height(height)) }
}

/** 卡片内的说明/状态文字，左右与 BasicComponent 对齐。 */
@Composable
fun Caption(text: String, color: Color = Tone.muted, modifier: Modifier = Modifier) {
    if (text.isBlank()) return
    Text(text, modifier = modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 10.dp),
        style = COUITheme.textStyles.bodyS, color = color)
}

/** 页面级提示条：进行中 / 成功 / 失败 三态，统一替代各页零散的提示。 */
enum class BannerKind { Progress, Success, Error, Info }

@Composable
fun Banner(text: String, kind: BannerKind, modifier: Modifier = Modifier) {
    if (text.isBlank()) return
    val tint = when (kind) {
        BannerKind.Progress, BannerKind.Info -> COUITheme.colorScheme.primary
        BannerKind.Success -> Tone.success
        BannerKind.Error -> Tone.danger
    }
    Row(
        modifier.padding(horizontal = 16.dp).padding(bottom = 16.dp).fillMaxWidth()
            .clip(RoundedCornerShape(16.dp)).background(tint.copy(alpha = 0.10f))
            .padding(horizontal = 16.dp, vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        if (kind == BannerKind.Progress) CircularProgressIndicator(size = 16.dp, strokeWidth = 2.dp)
        Text(text, style = COUITheme.textStyles.bodyM,
            color = if (kind == BannerKind.Error) Tone.danger else COUITheme.colorScheme.labelPrimary,
            modifier = Modifier.weight(1f))
    }
}

fun LazyListScope.banner(text: String, kind: BannerKind, key: String = "banner") {
    if (text.isNotBlank()) item(key = key) { Banner(text, kind) }
}

/** 状态徽标：小号圆角标签。 */
@Composable
fun Tag(text: String, color: Color = COUITheme.colorScheme.primary) {
    Box(Modifier.clip(RoundedCornerShape(6.dp)).background(color.copy(alpha = 0.12f)).padding(horizontal = 6.dp, vertical = 2.dp)) {
        Text(text, style = COUITheme.textStyles.tag, color = color, maxLines = 1)
    }
}

/** 只读信息行：标题 + 右侧值。 */
@Composable
fun InfoRow(title: String, value: String, summary: String? = null, valueColor: Color = Tone.muted, onClick: (() -> Unit)? = null) {
    BoxWithConstraints(Modifier.fillMaxWidth()) {
        val limit = maxWidth * 0.45f
        BasicComponent(title = title, summary = summary, onClick = onClick, endActions = {
            Text(value, style = COUITheme.textStyles.bodyS, color = valueColor, maxLines = 1,
                overflow = TextOverflow.Ellipsis, modifier = Modifier.widthIn(max = limit))
        })
    }
}

@Composable
fun SwitchRow(title: String, checked: Boolean, summary: String? = null, enabled: Boolean = true, onChange: (Boolean) -> Unit) {
    SwitchPreference(checked = checked, onCheckedChange = onChange, title = title, summary = summary, enabled = enabled)
}

@Composable
fun ArrowRow(title: String, summary: String? = null, value: String? = null, enabled: Boolean = true,
             startIcon: ImageVector? = null, startContent: (@Composable () -> Unit)? = null, onClick: () -> Unit) {
    val start = startContent ?: startIcon?.let { icon -> @Composable { RowIcon(icon) } }
    if (value.isNullOrEmpty()) {
        ArrowPreference(title = title, summary = summary, enabled = enabled, onClick = onClick, startAction = start)
    } else {
        BoxWithConstraints(Modifier.fillMaxWidth()) {
            val limit = maxWidth * 0.45f
            ArrowPreference(title = title, summary = summary, enabled = enabled, onClick = onClick,
                startAction = start, endActions = {
                    Text(value, style = COUITheme.textStyles.bodyS, color = Tone.muted, maxLines = 1,
                        overflow = TextOverflow.Ellipsis, modifier = Modifier.widthIn(max = limit))
                })
        }
    }
}

@Composable
fun RowIcon(icon: ImageVector, tint: Color = COUITheme.colorScheme.labelPrimary) {
    Icon(icon, contentDescription = null, tint = tint, modifier = Modifier.size(24.dp))
}

@Composable
fun DropdownRow(title: String, options: List<String>, selected: Int, summary: String? = null, enabled: Boolean = true, onSelect: (Int) -> Unit) {
    var expanded by remember { mutableStateOf(false) }
    OverlayLayer(expanded)
    OverlayDropdownPreference(
        onExpandedChange = { expanded = it },
        items = options,
        selectedIndex = selected.coerceIn(0, (options.size - 1).coerceAtLeast(0)),
        title = title,
        summary = summary,
        enabled = enabled && options.isNotEmpty(),
        onSelectedIndexChange = onSelect,
    )
}

/** 卡片底部的一组文字按钮。 */
@Composable
fun ButtonRow(modifier: Modifier = Modifier, content: @Composable RowScope.() -> Unit) {
    Row(modifier.fillMaxWidth().padding(horizontal = 16.dp).padding(bottom = 16.dp),
        horizontalArrangement = Arrangement.spacedBy(12.dp), content = content)
}

@Composable
fun RowScope.ActionButton(text: String, primary: Boolean = false, enabled: Boolean = true, onClick: () -> Unit) {
    TextButton(
        text = text,
        onClick = onClick,
        enabled = enabled,
        modifier = Modifier.weight(1f),
        minWidth = 0.dp,
        insideMargin = PaddingValues(horizontal = 8.dp, vertical = 12.dp),
        colors = if (primary) ButtonDefaults.textButtonColorsPrimary() else ButtonDefaults.textButtonColors(),
    )
}

@Composable
fun InputField(
    label: String,
    value: String,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    singleLine: Boolean = true,
    minLines: Int = 1,
    maxLines: Int = if (singleLine) 6 else 8,
    search: Boolean = false,
    onChange: (String) -> Unit,
) {
    // 原生输入元素：长按出系统文本菜单，输入法与自动填充走浏览器原生
    NativeField(label, value, modifier, enabled = enabled, singleLine = singleLine, minLines = minLines, maxLines = maxLines, search = search, onChange = onChange)
}

/** 确认对话框（WindowDialog），按钮固定为「取消 / 确认」。 */
@Composable
fun ConfirmDialog(
    show: Boolean,
    title: String,
    summary: String,
    confirm: String = "确定",
    danger: Boolean = false,
    onDismiss: () -> Unit,
    onConfirm: () -> Unit,
) {
    Dialog(show = show, title = title, summary = summary, onDismissRequest = onDismiss) {
        val action = DialogButtonBarAction(confirm, onClick = onConfirm)
        DialogButtonBar(
            negative = DialogButtonBarAction("取消", onClick = onDismiss),
            positive = if (danger) null else action,
            neutral = if (danger) action else null,
        )
    }
}

/** 文本编辑对话框：用于列表、地址等需要多行输入的字段。 */
@Composable
fun EditDialog(
    show: Boolean,
    title: String,
    initial: String,
    summary: String? = null,
    multiline: Boolean = false,
    onDismiss: () -> Unit,
    onSave: (String) -> String?,
) {
    var text by remember(show, initial) { mutableStateOf(initial) }
    var error by remember(show) { mutableStateOf("") }
    Dialog(show = show, title = title, summary = summary, onDismissRequest = onDismiss, body = {
        NativeField("", text, singleLine = !multiline, minLines = if (multiline) 4 else 1,
            maxLines = if (multiline) 10 else 6) { text = it; error = "" }
        if (error.isNotEmpty()) Text(error, style = COUITheme.textStyles.bodyS, color = Tone.danger)
    }) {
        DialogButtonBar(
            negative = DialogButtonBarAction("取消", onClick = onDismiss),
            positive = DialogButtonBarAction("确定", onClick = { error = onSave(text).orEmpty() }),
        )
    }
}

/** 空态：图标 + 一句话。 */
@Composable
fun EmptyState(icon: ImageVector, text: String, modifier: Modifier = Modifier) {
    Column(modifier.fillMaxWidth().padding(vertical = 32.dp), horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Icon(icon, null, tint = Tone.muted.copy(alpha = 0.6f), modifier = Modifier.size(40.dp))
        Text(text, style = COUITheme.textStyles.bodyM, color = Tone.muted)
    }
}

/** 代码/日志块：等宽、可选中。 */
@Composable
fun CodeBlock(text: String, modifier: Modifier = Modifier) {
    androidx.compose.foundation.text.selection.SelectionContainer {
        Text(text.ifEmpty { "（空）" }, modifier = modifier.fillMaxWidth().padding(16.dp), fontSize = 12.sp, lineHeight = 17.sp,
            fontFamily = androidx.compose.ui.text.font.FontFamily.Monospace, color = COUITheme.colorScheme.labelPrimary)
    }
}

fun formatBytes(bytes: Double?): String {
    if (bytes == null || !bytes.isFinite() || bytes < 0) return "—"
    val units = listOf("B", "KB", "MB", "GB", "TB")
    var amount = bytes
    var index = 0
    while (amount >= 1024 && index < units.lastIndex) { amount /= 1024; index++ }
    val text = if (index == 0 || amount >= 100) amount.toLong().toString() else ((amount * 10).toLong() / 10.0).toString()
    return "$text ${units[index]}"
}

/** 内核版本精简显示："Mihomo Meta alpha-smart-xxx android arm64 with go…" → "alpha-smart-xxx"。 */
fun shortVersion(raw: String): String {
    val text = raw.trim().removePrefix("Mihomo").trim().removePrefix("Meta").trim()
    return text.substringBefore(' ').ifBlank { raw.trim() }
}

/** 底部弹窗：根 Scaffold 承载的 COUI OverlayBottomSheet，系统返回键关闭。 */
@Composable
fun Sheet(
    show: Boolean,
    title: String? = null,
    onDismissRequest: () -> Unit,
    onDismissFinished: (() -> Unit)? = null,
    content: @Composable () -> Unit,
) {
    BackHandler(enabled = show, onBack = onDismissRequest)
    val layer = OverlayLayer(show)
    OverlayBottomSheet(show = show, title = title, showDragHandle = true,
        insideMargin = DpSize(24.dp, 0.dp), onDismissRequest = onDismissRequest,
        onDismissFinished = onDismissFinished) { CompositionLocalProvider(LocalFieldLayer provides layer, content = content) }
}

/** 对话框：根 Scaffold 承载的 COUI OverlayDialog，系统返回键关闭。 */
@Composable
fun Dialog(
    show: Boolean,
    title: String? = null,
    summary: String? = null,
    onDismissRequest: () -> Unit,
    body: (@Composable () -> Unit)? = null,
    content: @Composable () -> Unit,
) {
    BackHandler(enabled = show, onBack = onDismissRequest)
    val layer = OverlayLayer(show)
    OverlayDialog(
        show = show, title = title, summary = summary, onDismissRequest = onDismissRequest,
        customContent = if (body == null) null else {
            {
                CompositionLocalProvider(LocalFieldLayer provides layer) {
                    Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(horizontal = 24.dp),
                        verticalArrangement = Arrangement.spacedBy(12.dp)) { body() }
                }
            }
        },
        content = content,
    )
}
