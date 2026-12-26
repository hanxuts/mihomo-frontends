package mihomo

import androidx.compose.runtime.Composable
import io.github.suqi8.coui.kmp.basic.CardListGroup
import io.github.suqi8.coui.kmp.icon.COUIIcons
import io.github.suqi8.coui.kmp.icon.extended.Folder
import io.github.suqi8.coui.kmp.icon.extended.Link
import io.github.suqi8.coui.kmp.icon.extended.Notes
import io.github.suqi8.coui.kmp.icon.extended.Phone
import io.github.suqi8.coui.kmp.icon.extended.Reset
import io.github.suqi8.coui.kmp.icon.extended.SearchDevice
import io.github.suqi8.coui.kmp.icon.extended.Settings
import io.github.suqi8.coui.kmp.icon.extended.Share
import io.github.suqi8.coui.kmp.icon.extended.Store
import io.github.suqi8.coui.kmp.icon.extended.Tune
import io.github.suqi8.coui.kmp.icon.extended.Update

/** 更多：集中收纳全部二级管理入口。 */
@Composable
fun MorePage(onNavigate: (String) -> Unit) {
    Page(title = "更多") {
        group("设备与网络", "devices-network") {
            CardListGroup {
                item(key = "devices") {
                    ArrowRow("设备", "共享设备、热点与 Wi-Fi", startIcon = COUIIcons.SearchDevice) { onNavigate("devices") }
                }
                item(key = "tailscale") {
                    ArrowRow("Tailscale", "在外网安全访问本机与家里的设备", startIcon = COUIIcons.Share) { onNavigate("tailscale") }
                }
                item(key = "network") {
                    ArrowRow("共享高级设置", "共享方式、共享设备的 DNS 等", startIcon = COUIIcons.Tune) { onNavigate("network") }
                }
            }
        }
        group("配置与内核", "config-core") {
            CardListGroup {
                item(key = "profile") {
                    ArrowRow("内核配置", "订阅、分流规则、DNS 与透明代理参数", startIcon = COUIIcons.Settings) { onNavigate("profile") }
                }
                item(key = "updates") {
                    ArrowRow("更新", "模块、内核、面板、GEO 数据、订阅与规则集", startIcon = COUIIcons.Update) { onNavigate("updates") }
                }
                item(key = "substore") {
                    ArrowRow("Sub-Store", "合并、筛选多个机场订阅后交给内核", startIcon = COUIIcons.Store) { onNavigate("substore") }
                }
                item(key = "config") {
                    ArrowRow("配置文件与备份", "查看、导入与恢复配置", startIcon = COUIIcons.Folder) { onNavigate("config") }
                }
            }
        }
        group("远程与增强", "remote") {
            CardListGroup {
                item(key = "webui") {
                    ArrowRow("网页管理", "在其它设备的浏览器里管理本模块", startIcon = COUIIcons.Link) { onNavigate("webui") }
                }
                item(key = "enhanced") {
                    ArrowRow("设备控制", "增强功能：短信、电量、热点、终端与屏幕", startIcon = COUIIcons.Phone) { onNavigate("enhanced") }
                }
            }
        }
        group("诊断与维护", "maintenance") {
            CardListGroup {
                item(key = "logs") {
                    ArrowRow("日志", "排查连不上、规则不生效等问题", startIcon = COUIIcons.Notes) { onNavigate("logs") }
                }
                item(key = "setup") {
                    ArrowRow("重新运行向导", "重新检测本机网络并生成配置", startIcon = COUIIcons.Reset) { onNavigate("setup") }
                }
            }
        }
    }
}
