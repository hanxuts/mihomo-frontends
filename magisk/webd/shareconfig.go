package main

// 共用配置：从本机配置导出可共用的部分，以及把远端的共用配置与本机设置合并。
// 只处理文本，不读写文件、不访问网络。
//
// 归属按顶层键划分：localKeys 里的键属于设备自己（端口、控制器、eBPF 入站、IPv6 等），导出时去掉、拉取时保留本机的；
// 其余的键（订阅、节点、策略组、规则、规则集、DNS 上游……）属于共用部分，以远端为准。
// LuCI 的 share.uc 是同样的规则，两边共用 luci/tests/fixtures/share 里的用例，修改时保持一致。

import (
	"bytes"
	"errors"
	"fmt"
	"path"
	"reflect"
	"regexp"
	"strconv"
	"strings"

	"go.yaml.in/yaml/v3"
)

var localKeys = keySet(
	"port", "socks-port", "mixed-port", "redir-port", "tproxy-port", "allow-lan", "bind-address",
	"lan-allowed-ips", "lan-disallowed-ips", "authentication", "skip-auth-prefixes",
	"secret", "external-controller", "external-controller-tls", "external-controller-unix", "external-controller-pipe",
	"external-controller-cors", "external-ui", "external-ui-name", "external-ui-url", "external-doh-server", "tls",
	"listeners", "tunnels", "ss-config", "vmess-config", "tuic-server", "tun", "ebpf", "iptables",
	"interface-name", "routing-mark", "ipv6", "mode", "log-level", "find-process-mode", "geodata-loader", "geox-path",
	"keep-alive-idle", "keep-alive-interval", "disable-keep-alive",
)

// dns 里属于设备自己的键
var localDNSKeys = []string{"listen", "ipv6"}

// tailscale 出站里属于设备自己的键：登录身份、本机名，以及这台设备对外提供的服务
var localTailscaleKeys = []string{"hostname", "auth-key", "state-dir", "ephemeral", "listen-port",
	"advertise-routes", "advertise-exit-node", "advertise-tags", "serve"}

var providerDirs = [][2]string{{"proxy-providers", "proxy_provider"}, {"rule-providers", "rule_provider"}}

const (
	deadMirror  = "https://ghfast.top/"
	shareHeader = "# mihomo 共用配置：不含端口、面板密钥、入站等本机设置。含有订阅地址，只能放在私有仓库。\n"
	localHeader = "# 以下是本机设置，同步共用配置时保留\n"
)

var (
	topKeyLine    = regexp.MustCompile(`^([A-Za-z0-9_][A-Za-z0-9_.-]*):( |$)`)
	commentedKey  = regexp.MustCompile(`^#+[ \t]*([A-Za-z0-9_][A-Za-z0-9_.-]*):( |$)`)
	astralEscape  = regexp.MustCompile(`\\(\\|U[0-9A-Fa-f]{8})`)
	dnsHijackRule = regexp.MustCompile(`^DST-PORT[ \t]*,[ \t]*53[ \t]*,`)
)

func keySet(names ...string) map[string]bool {
	set := make(map[string]bool, len(names))
	for _, name := range names {
		set[name] = true
	}
	return set
}

// ---------- YAML ----------

// parseConfig 解析一份配置：返回展开了锚点与合并键的顶层映射
func parseConfig(text string) (*yaml.Node, error) {
	var doc yaml.Node
	if err := yaml.Unmarshal([]byte(text), &doc); err != nil {
		return nil, fmt.Errorf("YAML 语法错误：%s", strings.TrimPrefix(err.Error(), "yaml: "))
	}
	if len(doc.Content) != 1 || doc.Content[0].Kind != yaml.MappingNode {
		return nil, errors.New("不是 YAML 格式的 mihomo 配置")
	}
	// 解码会检查重复的键与异常的别名嵌套，通过后才展开
	var plain any
	if err := doc.Decode(&plain); err != nil {
		return nil, fmt.Errorf("YAML 语法错误：%s", strings.TrimPrefix(err.Error(), "yaml: "))
	}
	return explode(doc.Content[0]), nil
}

// explode 返回去掉锚点、别名与合并键（<<）的副本；显式写出的键优先于合并来的键
func explode(node *yaml.Node) *yaml.Node {
	if node.Kind == yaml.AliasNode {
		return explode(node.Alias)
	}
	copied := *node
	copied.Anchor = ""
	copied.Content = nil
	if node.Kind != yaml.MappingNode {
		for _, child := range node.Content {
			copied.Content = append(copied.Content, explode(child))
		}
		return &copied
	}
	for index := 0; index+1 < len(node.Content); index += 2 {
		key, value := node.Content[index], node.Content[index+1]
		if key.Tag != "!!merge" {
			copied.Content = append(copied.Content, explode(key), explode(value))
			continue
		}
		source := explode(value)
		parts := []*yaml.Node{source}
		if source.Kind == yaml.SequenceNode {
			parts = source.Content
		}
		for _, part := range parts {
			for at := 0; at+1 < len(part.Content); at += 2 {
				name := part.Content[at].Value
				if explicitKey(node, name) || mapGet(&copied, name) != nil {
					continue
				}
				copied.Content = append(copied.Content, part.Content[at], part.Content[at+1])
			}
		}
	}
	return &copied
}

func explicitKey(node *yaml.Node, name string) bool {
	for index := 0; index+1 < len(node.Content); index += 2 {
		if node.Content[index].Tag != "!!merge" && node.Content[index].Value == name {
			return true
		}
	}
	return false
}

func mapIndex(node *yaml.Node, name string) int {
	if node == nil || node.Kind != yaml.MappingNode {
		return -1
	}
	for index := 0; index+1 < len(node.Content); index += 2 {
		if node.Content[index].Value == name {
			return index
		}
	}
	return -1
}

func mapGet(node *yaml.Node, name string) *yaml.Node {
	if index := mapIndex(node, name); index >= 0 {
		return node.Content[index+1]
	}
	return nil
}

func mapSet(node *yaml.Node, name string, value *yaml.Node, replace bool) {
	if index := mapIndex(node, name); index >= 0 {
		if replace {
			node.Content[index+1] = value
		}
		return
	}
	node.Content = append(node.Content, stringNode(name), value)
}

func mapDelete(node *yaml.Node, name string) bool {
	index := mapIndex(node, name)
	if index < 0 {
		return false
	}
	node.Content = append(node.Content[:index:index], node.Content[index+2:]...)
	return true
}

func stringNode(value string) *yaml.Node {
	node := &yaml.Node{}
	node.SetString(value)
	return node
}

func boolNode(value bool) *yaml.Node {
	return &yaml.Node{Kind: yaml.ScalarNode, Tag: "!!bool", Value: strconv.FormatBool(value)}
}

func isSeq(node *yaml.Node) bool { return node != nil && node.Kind == yaml.SequenceNode }
func isMap(node *yaml.Node) bool { return node != nil && node.Kind == yaml.MappingNode }

func scalar(node *yaml.Node) string {
	if node == nil || node.Kind != yaml.ScalarNode || node.Tag == "!!null" {
		return ""
	}
	return node.Value
}

func encodeNode(node *yaml.Node) (string, error) {
	var out bytes.Buffer
	encoder := yaml.NewEncoder(&out)
	encoder.SetIndent(2)
	if err := encoder.Encode(node); err != nil {
		return "", err
	}
	encoder.Close()
	// 编码器把 emoji 等写成 \UXXXXXXXX，还原成原字符；\\ 原样保留
	return astralEscape.ReplaceAllStringFunc(out.String(), func(match string) string {
		if match == `\\` {
			return match
		}
		code, err := strconv.ParseUint(match[2:], 16, 32)
		if err != nil || code < 0x10000 || code > 0x10FFFF {
			return match
		}
		return string(rune(code))
	}), nil
}

func sameData(left, right *yaml.Node) bool {
	var a, b any
	return left.Decode(&a) == nil && right.Decode(&b) == nil && reflect.DeepEqual(a, b)
}

// ---------- 按顶层段落改写原文 ----------

type section struct {
	key        string
	start, end int
}

func isFiller(line string) bool { return strings.TrimSpace(line) == "" || line[0] == '#' }

// sections 返回每个顶层键的行范围 [start, end)；段末的空行与顶格注释归下一段。无法识别的写法返回 nil
func sections(lines []string) []section {
	var list []section
	seen := map[string]bool{}
	for index, line := range lines {
		if line == "" || strings.ContainsRune(" \t#", rune(line[0])) {
			continue
		}
		match := topKeyLine.FindStringSubmatch(line)
		if match == nil || seen[match[1]] {
			return nil
		}
		seen[match[1]] = true
		list = append(list, section{key: match[1], start: index})
	}
	for index := range list {
		end := len(lines)
		if index+1 < len(list) {
			end = list[index+1].start
		}
		for end > list[index].start+1 && isFiller(lines[end-1]) {
			end--
		}
		list[index].end = end
	}
	return list
}

func splitLines(text string) []string {
	return strings.Split(strings.ReplaceAll(strings.TrimPrefix(text, "\ufeff"), "\r\n", "\n"), "\n")
}

// dropSections 删掉属于设备自己的段落、紧贴在它们上方的注释，以及被注释掉的本机设置（可能含有旧密钥）
func dropSections(text string, drop map[string]bool) (string, bool) {
	lines := splitLines(text)
	list := sections(lines)
	if list == nil {
		return "", false
	}
	removed := make([]bool, len(lines))
	for _, item := range list {
		if !drop[item.key] {
			continue
		}
		start := item.start
		for start > 0 && strings.HasPrefix(lines[start-1], "#") {
			start--
		}
		for index := start; index < item.end; index++ {
			removed[index] = true
		}
	}
	var kept []string
	for index, line := range lines {
		if match := commentedKey.FindStringSubmatch(line); match != nil && drop[match[1]] {
			continue
		}
		if !removed[index] {
			kept = append(kept, line)
		}
	}
	return strings.Join(kept, "\n"), true
}

// rewrite 把 text 去掉本机段落后改写成与 want 数据相同的配置：没有变化的段落保持原文，
// 有变化的段落重新编码，多出来的键（本机设置）追加在末尾。原文结构特殊或引用了被删掉的锚点时，整份重新编码。
func rewrite(text string, want *yaml.Node, header string) (string, error) {
	if out, ok := spliceSections(text, want, header); ok {
		// 拼接结果的数据必须与期望一致
		if parsed, err := parseConfig(out); err == nil && sameData(parsed, want) {
			return out, nil
		}
	}
	return encodeNode(want)
}

func spliceSections(text string, want *yaml.Node, header string) (string, bool) {
	text, ok := dropSections(text, localKeys)
	if !ok {
		return "", false
	}
	base, err := parseConfig(text)
	if err != nil {
		return "", false
	}
	lines := splitLines(text)
	list := sections(lines)
	replaced := map[string]string{}
	var added strings.Builder
	for index := 0; index+1 < len(want.Content); index += 2 {
		name, value := want.Content[index].Value, want.Content[index+1]
		current := mapGet(base, name)
		if current != nil && sameData(current, value) {
			continue
		}
		piece, err := encodeNode(&yaml.Node{Kind: yaml.MappingNode, Content: []*yaml.Node{stringNode(name), value}})
		if err != nil {
			return "", false
		}
		if current != nil {
			replaced[name] = strings.TrimRight(piece, "\n")
		} else {
			added.WriteString(piece)
		}
	}
	var out []string
	next := 0
	for _, item := range list {
		if mapGet(want, item.key) == nil {
			out = append(out, lines[next:item.start]...)
			next = item.end
		} else if piece, changed := replaced[item.key]; changed {
			out = append(append(out, lines[next:item.start]...), piece)
			next = item.end
		}
	}
	out = append(out, lines[next:]...)
	body := strings.TrimRight(strings.Join(out, "\n"), "\n")
	if body != "" {
		body += "\n"
	}
	if added.Len() > 0 {
		body += "\n" + header + added.String()
	}
	return body, true
}

// ---------- 导出 ----------

// exportShared 从本机配置导出共用部分；home 是本机的数据目录，订阅与规则集里指向它的绝对路径改成相对路径
func exportShared(text, home string) (string, error) {
	want, err := parseConfig(text)
	if err != nil {
		return "", err
	}
	for name := range localKeys {
		mapDelete(want, name)
	}
	if len(want.Content) == 0 {
		return "", errors.New("配置里没有可以共用的内容")
	}
	if dns := mapGet(want, "dns"); isMap(dns) {
		for _, name := range localDNSKeys {
			mapDelete(dns, name)
		}
	}
	for _, item := range tailscaleProxies(want) {
		for _, name := range localTailscaleKeys {
			mapDelete(item, name)
		}
	}
	eachProviderPath(want, func(_ string, node *yaml.Node) {
		if strings.HasPrefix(node.Value, home+"/") {
			node.SetString("./" + node.Value[len(home)+1:])
		}
	})
	out, err := rewrite(text, want, "")
	if err != nil {
		return "", err
	}
	if !strings.HasPrefix(out, shareHeader) {
		out = shareHeader + "\n" + strings.TrimLeft(out, "\n")
	}
	return replaceMirror(out), nil
}

// ---------- 合并 ----------

// mergeShared 用远端的共用配置替换本机配置的共用部分，本机设置取自 local
func mergeShared(shared, local, home string) (string, error) {
	want, err := parseConfig(shared)
	if err != nil {
		return "", fmt.Errorf("远端配置有误：%w", err)
	}
	if !looksShared(want) {
		return "", errors.New("远端文件里没有订阅、节点、策略组或规则，不像 mihomo 配置")
	}
	device, err := parseConfig(local)
	if err != nil {
		return "", fmt.Errorf("本机配置有误：%w", err)
	}
	for name := range localKeys {
		mapDelete(want, name)
	}
	for index := 0; index+1 < len(device.Content); index += 2 {
		if name := device.Content[index].Value; localKeys[name] {
			mapSet(want, name, device.Content[index+1], true)
		}
	}
	mergeDNS(want, device)
	mergeTailscale(want, device)
	eachProviderPath(want, func(dir string, node *yaml.Node) {
		if outsideHome(node.Value, home) {
			node.SetString("./" + dir + "/" + baseName(node.Value))
		}
	})
	filterBypassSets(want)
	if hasEBPF(want) {
		ensureDNSHijack(want)
	}
	out, err := rewrite(strings.TrimPrefix(shared, shareHeader), want, localHeader)
	if err != nil {
		return "", err
	}
	return replaceMirror(out), nil
}

func looksShared(config *yaml.Node) bool {
	for _, name := range []string{"proxies", "proxy-providers", "proxy-groups", "rules"} {
		if node := mapGet(config, name); node != nil && len(node.Content) > 0 {
			return true
		}
	}
	return false
}

// mergeDNS：监听地址与 IPv6 解析跟随本机；远端没有 dns 时整段保留本机的
func mergeDNS(want, device *yaml.Node) {
	own, dns := mapGet(device, "dns"), mapGet(want, "dns")
	if dns == nil {
		if own != nil {
			mapSet(want, "dns", own, true)
		}
		return
	}
	if !isMap(dns) {
		return
	}
	for _, name := range localDNSKeys {
		if value := mapGet(own, name); value != nil {
			mapSet(dns, name, value, true)
		} else {
			mapDelete(dns, name)
		}
	}
}

func tailscaleProxies(config *yaml.Node) []*yaml.Node {
	var list []*yaml.Node
	if proxies := mapGet(config, "proxies"); isSeq(proxies) {
		for _, item := range proxies.Content {
			if scalar(mapGet(item, "type")) == "tailscale" {
				list = append(list, item)
			}
		}
	}
	return list
}

// mergeTailscale：每台设备有自己的登录身份。本机已有同名的 tailscale 出站（或两边都只有一个）时沿用本机的，
// 否则去掉远端带来的身份信息，由内核用本机名新登录
func mergeTailscale(want, device *yaml.Node) {
	remote, own := tailscaleProxies(want), tailscaleProxies(device)
	for _, item := range remote {
		var mine *yaml.Node
		for _, candidate := range own {
			if scalar(mapGet(candidate, "name")) == scalar(mapGet(item, "name")) {
				mine = candidate
			}
		}
		if mine == nil && len(remote) == 1 && len(own) == 1 {
			mine = own[0]
		}
		if mine != nil {
			name := mapGet(item, "name")
			copied := explode(mine)
			mapSet(copied, "name", name, true)
			*item = *copied
			continue
		}
		for _, name := range localTailscaleKeys {
			mapDelete(item, name)
		}
	}
}

func eachProviderPath(config *yaml.Node, visit func(dir string, node *yaml.Node)) {
	for _, pair := range providerDirs {
		providers := mapGet(config, pair[0])
		if !isMap(providers) {
			continue
		}
		for index := 1; index < len(providers.Content); index += 2 {
			if node := mapGet(providers.Content[index], "path"); scalar(node) != "" {
				visit(pair[1], node)
			}
		}
	}
}

// outsideHome：指向数据目录以外的路径，内核会拒绝加载
func outsideHome(value, home string) bool {
	for _, part := range strings.Split(value, "/") {
		if part == ".." {
			return true
		}
	}
	return strings.HasPrefix(value, "/") && !strings.HasPrefix(value, home+"/")
}

func baseName(value string) string {
	if name := path.Base(value); name != "/" && name != "." && name != ".." {
		return name
	}
	return "file"
}

func ebpfListeners(config *yaml.Node) []*yaml.Node {
	var list []*yaml.Node
	if listeners := mapGet(config, "listeners"); isSeq(listeners) {
		for _, item := range listeners.Content {
			if scalar(mapGet(item, "type")) == "ebpf" {
				list = append(list, item)
			}
		}
	}
	return list
}

func hasEBPF(config *yaml.Node) bool { return len(ebpfListeners(config)) > 0 }

// filterBypassSets：本机的 eBPF 入站引用的规则集要在合并后的配置里存在且是 ipcidr 类型，否则内核拒绝启动
func filterBypassSets(config *yaml.Node) {
	providers := mapGet(config, "rule-providers")
	for _, listener := range ebpfListeners(config) {
		for _, scope := range []*yaml.Node{listener, mapGet(listener, "local"), mapGet(listener, "shared")} {
			sets := mapGet(scope, "bypass-rule-set")
			if !isSeq(sets) {
				continue
			}
			var kept []*yaml.Node
			for _, item := range sets.Content {
				if scalar(mapGet(mapGet(providers, scalar(item)), "behavior")) == "ipcidr" {
					kept = append(kept, item)
				}
			}
			sets.Content = kept
			if len(kept) == 0 {
				mapDelete(scope, "bypass-rule-set")
			}
		}
	}
}

// ensureDNSHijack：eBPF 劫持的 53 端口请求要交给 dns 模块，远端配置来自电脑时可能没有这部分
func ensureDNSHijack(config *yaml.Node) {
	if dns := mapGet(config, "dns"); isMap(dns) && scalar(mapGet(dns, "enable")) != "true" {
		mapSet(dns, "enable", boolNode(true), true)
	}
	taken := map[string]bool{}
	name := ""
	for _, section := range []string{"proxies", "proxy-groups"} {
		list := mapGet(config, section)
		if !isSeq(list) {
			continue
		}
		for _, item := range list.Content {
			taken[scalar(mapGet(item, "name"))] = true
			if name == "" && section == "proxies" && scalar(mapGet(item, "type")) == "dns" {
				name = scalar(mapGet(item, "name"))
			}
		}
	}
	if name == "" {
		name = "DNS_Hijack"
		for index := 2; taken[name]; index++ {
			name = fmt.Sprintf("DNS_Hijack-%d", index)
		}
		item := &yaml.Node{Kind: yaml.MappingNode, Content: []*yaml.Node{stringNode("name"), stringNode(name), stringNode("type"), stringNode("dns")}}
		appendTo(config, "proxies", item, false)
	}
	if rules := mapGet(config, "rules"); isSeq(rules) {
		for _, item := range rules.Content {
			if rule := strings.TrimSpace(scalar(item)); dnsHijackRule.MatchString(rule) && ruleTarget(rule) == name {
				return
			}
		}
	}
	appendTo(config, "rules", stringNode("DST-PORT,53,"+name), true)
}

func ruleTarget(rule string) string {
	parts := strings.Split(rule, ",")
	last := len(parts) - 1
	for last > 0 {
		option := strings.ToLower(strings.TrimSpace(parts[last]))
		if option != "no-resolve" && option != "src" {
			break
		}
		last--
	}
	return strings.TrimSpace(parts[last])
}

func appendTo(config *yaml.Node, name string, item *yaml.Node, first bool) {
	list := mapGet(config, name)
	if !isSeq(list) {
		mapSet(config, name, &yaml.Node{Kind: yaml.SequenceNode, Content: []*yaml.Node{item}}, true)
		return
	}
	if first {
		list.Content = append([]*yaml.Node{item}, list.Content...)
	} else {
		list.Content = append(list.Content, item)
	}
}

// replaceMirror 把已停止服务的 GitHub 镜像换成默认镜像
func replaceMirror(text string) string {
	return strings.ReplaceAll(text, deadMirror, builtinMirrors[0])
}
