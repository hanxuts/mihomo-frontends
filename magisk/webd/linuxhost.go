package main

// Linux 无界面版（linux/）：检测本机能用哪种透明代理方式，并按这台机器的选择生成运行配置。
//
//	mihomo-webd machine -data DIR probe                                  本机能力（JSON）
//	mihomo-webd machine -data DIR modes auto|ebpf|tun|off                依次尝试的方式，空格分隔
//	mihomo-webd machine -data DIR render SRC OUT MODE GATEWAY IFACES NFT  生成运行配置
//
// 源配置 config.yaml 只写一份（eBPF 入站的写法与手机、路由器相同），用哪种方式由运行配置决定：
// 换方式、换网卡都不用改源配置，配置同步也不会把它改掉。

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"regexp"
	"runtime"
	"strconv"
	"strings"

	"go.yaml.in/yaml/v3"
)

// onLinux：由 linux/scripts/linux-env.sh 与 systemd 单元设置。不看文件系统，测试与手机模块不受影响
func onLinux() bool { return os.Getenv("MIHOMO_PLATFORM") == "linux" }

// ---------- 内核 ----------

// amd64V3 要求的指令集；缺任何一项就用兼容版，否则内核一启动就报「不支持的指令」
var amd64V3 = []string{"avx", "avx2", "bmi1", "bmi2", "f16c", "fma", "abm", "movbe", "xsave"}

func linuxAssets(goarch, cpuinfo string) []string {
	switch goarch {
	case "arm64":
		return []string{"linux-arm64"}
	case "amd64":
		compatible := []string{"linux-amd64-v1", "linux-amd64-compatible"}
		line := regexp.MustCompile(`(?m)^flags\s*:(.*)$`).FindStringSubmatch(cpuinfo)
		if line == nil {
			return compatible
		}
		flags := keySet(strings.Fields(line[1])...)
		for _, name := range amd64V3 {
			if !flags[name] {
				return compatible
			}
		}
		return append([]string{"linux-amd64-v3"}, compatible...)
	}
	return nil
}

// ---------- 本机能力 ----------

type machine struct {
	kernel     string
	ebpf       bool
	ebpfReason string
	tun        bool
}

var kernelNumber = regexp.MustCompile(`^(\d+)\.(\d+)`)

func kernelAtLeast(release string, major, minor int) bool {
	match := kernelNumber.FindStringSubmatch(release)
	if match == nil {
		return false
	}
	left, _ := strconv.Atoi(match[1])
	right, _ := strconv.Atoi(match[2])
	return left > major || (left == major && right >= minor)
}

// ebpfBlocker 返回 eBPF 用不了的原因；空串表示条件具备（最终以内核能否挂上为准，挂不上时自动改用 TUN）
func ebpfBlocker(release, mounts string, btf bool) string {
	if !kernelAtLeast(release, 5, 10) {
		return "系统内核 " + release + " 太旧（需要 5.10 以上）"
	}
	if !btf {
		return "系统内核没有 BTF 信息"
	}
	for _, line := range strings.Split(mounts, "\n") {
		if part := strings.Fields(line); len(part) > 2 && part[2] == "cgroup2" {
			return ""
		}
	}
	return "没有挂载 cgroup v2"
}

func detectMachine() machine {
	readText := func(path string) string {
		data, _ := os.ReadFile(path)
		return strings.TrimSpace(string(data))
	}
	found := machine{kernel: readText("/proc/sys/kernel/osrelease")}
	_, btfErr := os.Stat("/sys/kernel/btf/vmlinux")
	found.ebpfReason = ebpfBlocker(found.kernel, readText("/proc/mounts"), btfErr == nil)
	found.ebpf = found.ebpfReason == ""
	if file, err := os.OpenFile("/dev/net/tun", os.O_RDWR, 0); err == nil {
		file.Close()
		found.tun = true
	}
	return found
}

// proxyModes 按顺序列出要尝试的方式。last 是上次成功启动的「方式 系统内核版本」：
// 上次 eBPF 没能挂上、已经改用 TUN 时，系统内核没换就不再重试，免得每次开机都多等一轮
func proxyModes(mode string, host machine, last string) ([]string, error) {
	switch mode {
	case "ebpf", "tun", "off":
		return []string{mode}, nil
	case "auto":
	default:
		return nil, errors.New("代理方式须为 auto、ebpf、tun 或 off")
	}
	var modes []string
	if host.ebpf {
		modes = append(modes, "ebpf")
	}
	if host.tun {
		modes = append(modes, "tun")
	}
	if len(modes) == 0 {
		return nil, errors.New("这台机器用不了 eBPF（" + host.ebpfReason + "），也没有 /dev/net/tun；可改为「仅代理端口」")
	}
	if len(modes) == 2 && last == "tun "+host.kernel {
		modes[0], modes[1] = modes[1], modes[0]
	}
	return modes, nil
}

func machineCommand(env toolEnv, args []string) (string, error) {
	usage := errors.New("用法: machine probe|modes MODE|render SRC OUT MODE GATEWAY IFACES NFT")
	if len(args) == 0 {
		return "", usage
	}
	switch {
	case args[0] == "probe" && len(args) == 1:
		host := detectMachine()
		data, err := marshalPlain(okObj(field{"kernel", host.kernel}, field{"ebpf", host.ebpf}, field{"ebpf_reason", host.ebpfReason},
			field{"tun", host.tun}))
		return string(data), err
	case args[0] == "modes" && len(args) == 2:
		last, _ := os.ReadFile(env.data + "/proxy.active")
		modes, err := proxyModes(args[1], detectMachine(), strings.TrimSpace(string(last)))
		return strings.Join(modes, " "), err
	case args[0] == "render" && len(args) == 7:
		source, err := os.ReadFile(args[1])
		if err != nil {
			return "", err
		}
		out, err := renderMachine(string(source), machineOptions{mode: args[3], gateway: args[4] == "1", interfaces: splitList(args[5]), nft: args[6] == "1"})
		if err != nil {
			return "", err
		}
		return "", writeFileAtomic(args[2], "", []byte(out), 0o600)
	}
	return "", usage
}

func splitList(value string) []string {
	var list []string
	for _, item := range strings.Split(value, ",") {
		if item = strings.TrimSpace(item); item != "" {
			list = append(list, item)
		}
	}
	return list
}

// ---------- 运行配置 ----------

type machineOptions struct {
	mode       string
	gateway    bool
	interfaces []string
	nft        bool
}

func seqNode(values ...string) *yaml.Node {
	node := &yaml.Node{Kind: yaml.SequenceNode, Style: yaml.FlowStyle}
	for _, value := range values {
		node.Content = append(node.Content, stringNode(value))
	}
	return node
}

func ensureMap(parent *yaml.Node, name string) *yaml.Node {
	node := mapGet(parent, name)
	if !isMap(node) {
		node = &yaml.Node{Kind: yaml.MappingNode}
		mapSet(parent, name, node, true)
	}
	node.Style = 0
	return node
}

// renderMachine 由源配置生成运行配置。首行注释记录这份配置的方式、是否网关与网卡，供脚本设置转发规则
func renderMachine(text string, options machineOptions) (string, error) {
	config, err := parseConfig(text)
	if err != nil {
		return "", err
	}
	if options.gateway && options.mode != "off" && len(options.interfaces) == 0 {
		return "", errors.New("没有可用作网关的网卡，请在设置里选择连接局域网的网卡")
	}
	for _, name := range []string{"ebpf", "iptables"} {
		mapDelete(config, name)
	}
	switch options.mode {
	case "ebpf":
		renderEBPF(config, options)
	case "tun":
		renderTUN(config, options)
	case "off":
		dropEBPF(config)
		mapSet(ensureMap(config, "tun"), "enable", boolNode(false), true)
	default:
		return "", errors.New("代理方式须为 ebpf、tun 或 off")
	}
	body, err := encodeNode(config)
	if err != nil {
		return "", err
	}
	gateway := "0"
	if options.gateway && options.mode != "off" {
		gateway = "1"
	}
	return fmt.Sprintf("# mode=%s gateway=%s interfaces=%s\n%s", options.mode, gateway, strings.Join(options.interfaces, ","), body), nil
}

func dropEBPF(config *yaml.Node) {
	listeners := mapGet(config, "listeners")
	if !isSeq(listeners) {
		return
	}
	var kept []*yaml.Node
	for _, item := range listeners.Content {
		if scalar(mapGet(item, "type")) != "ebpf" {
			kept = append(kept, item)
		}
	}
	if listeners.Content = kept; len(kept) == 0 {
		mapDelete(config, "listeners")
	}
}

func renderEBPF(config *yaml.Node, options machineOptions) {
	mapSet(ensureMap(config, "tun"), "enable", boolNode(false), true)
	found := ebpfListeners(config)
	var listener *yaml.Node
	if len(found) > 0 {
		listener = found[0]
	} else {
		listener = &yaml.Node{Kind: yaml.MappingNode}
		mapSet(listener, "name", stringNode("ebpf-in"), true)
		mapSet(listener, "type", stringNode("ebpf"), true)
	}
	dropEBPF(config)
	appendTo(config, "listeners", listener, false)
	mapDelete(listener, "mode")
	for _, name := range []string{"local", "shared"} {
		role := ensureMap(listener, name)
		for _, key := range []string{"enabled", "include-package", "exclude-package", "include-android-user"} {
			mapDelete(role, key)
		}
		mapSet(role, "enable", boolNode(name == "local" || options.gateway), true)
	}
	shared := mapGet(listener, "shared")
	mapDelete(shared, "interface")
	if options.gateway {
		mapSet(shared, "interface", seqNode(options.interfaces...), true)
		// 只有一张网卡的旁路网关，这张网卡同时是上网出口，默认会被跳过
		mapSet(shared, "allow-default-upstream", boolNode(true), true)
	}
	filterBypassSets(config)
	ensureDNSHijack(config)
}

func renderTUN(config *yaml.Node, options machineOptions) {
	dropEBPF(config)
	tun := ensureMap(config, "tun")
	for _, name := range []string{"enable", "auto-route"} {
		mapSet(tun, name, boolNode(true), true)
	}
	mapSet(tun, "stack", stringNode("mixed"), false)
	mapSet(tun, "device", stringNode("mihomo"), false)
	mapSet(tun, "auto-detect-interface", boolNode(true), false)
	mapSet(tun, "dns-hijack", seqNode("any:53", "tcp://any:53"), false)
	// 有 nftables 时 TCP 走重定向，转发更快，也不受 Docker 的转发规则影响；没有时强开会启动失败
	mapSet(tun, "auto-redirect", boolNode(options.nft), !options.nft)
	mapSet(ensureMap(config, "dns"), "enable", boolNode(true), true)
}

// ---------- 首次同步 ----------

// linuxBaseline 是还没有配置时的本机设置：无界面的机器可以直接从共用配置开始，不必先走网页向导
func linuxBaseline() string {
	secret := make([]byte, 16)
	_, _ = rand.Read(secret)
	return `mixed-port: 7890
allow-lan: false
mode: rule
ipv6: true
log-level: warning
find-process-mode: off
external-controller: 127.0.0.1:9090
secret: ` + "\"" + hex.EncodeToString(secret) + "\"" + `
external-ui: ./dashboard
external-ui-url: ` + builtinMirrors[0] + `https://github.com/Zephyruso/zashboard/releases/latest/download/dist.zip
dns:
  ipv6: false
listeners:
  - name: ebpf-in
    type: ebpf
    network: [tcp, udp]
    udp-timeout: 300
    local:
      data-plane: cgroup
      ipv6: true
      bypass-private-address: true
    shared:
      data-plane: packet_rewrite
      dns-mode: hijack
      ipv6: true
      bypass-private-address: true
`
}

// localConfig 读取本机配置；Linux 版还没有配置时用初始设置
func (e toolEnv) localConfig() (string, error) {
	data, err := os.ReadFile(e.config())
	if err == nil && len(data) > 0 {
		return string(data), nil
	}
	if onLinux() && (err == nil || errors.Is(err, os.ErrNotExist)) {
		return linuxBaseline(), nil
	}
	return "", errSyncNoSetup
}

func hostCPUInfo() string {
	data, _ := os.ReadFile("/proc/cpuinfo")
	return string(data)
}

// coreAssets 按平台列出可用的内核资源名，靠前的优先
func coreAssets() []string {
	if onLinux() {
		return linuxAssets(runtime.GOARCH, hostCPUInfo())
	}
	if asset, ok := assetFor(cpuABI(), runtime.GOARCH); ok {
		return []string{asset}
	}
	return nil
}
