package main

// 配置同步（scripts/sync.sh）：从私有仓库或任意 https 地址取共用配置，与本机设置合并。
//
//	mihomo-webd sync -data DIR status
//	mihomo-webd sync -data DIR set BASE64_JSON          {enabled, url, token, clear_token, hours}
//	mihomo-webd sync -data DIR export                   输出本机配置里可共用的部分
//	mihomo-webd sync -data DIR download REMOTE [auto]   下载到 REMOTE；定时任务里远端没有变化时不写文件
//	mihomo-webd sync -data DIR merge REMOTE OUT         合并后写到 OUT；与现有配置相同时不写文件
//	mihomo-webd sync -data DIR record REMOTE ok|fail [原因]
//
// 应用、备份与回滚沿用 policy-lib.sh 的 apply_config_file。只拉取，不上传。
// 设置与令牌在 sync.json（0600）；令牌不会输出，经标准输入交给 curl，不出现在命令行里。
// sync.next 是下次同步的时间（秒），policy.sh 的巡检只比较这个文件，未开启时不存在。

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
)

type syncLast struct {
	Time      int64  `json:"time"`
	OK        bool   `json:"ok"`
	Unchanged bool   `json:"unchanged"`
	Error     string `json:"error"`
}

type syncState struct {
	Enabled   bool      `json:"enabled"`
	URL       string    `json:"url"`
	Token     string    `json:"token"`
	Hours     int       `json:"hours"`
	SHA       string    `json:"sha"`
	FailedSHA string    `json:"failed_sha"`
	Last      *syncLast `json:"last"`
}

const (
	defaultSyncHours = 6
	maxShareSize     = 4 << 20
	syncRetry        = 30 * time.Minute
)

var (
	syncHours      = []int{1, 3, 6, 12, 24}
	syncToken      = regexp.MustCompile(`^[A-Za-z0-9_.~+/=-]{1,512}$`)
	githubPage     = regexp.MustCompile(`^https?://(?:www\.)?github\.com/([^/]+)/([^/]+)(/.*)?$`)
	githubFile     = regexp.MustCompile(`^/(?:blob|raw)/([^/]+/.+)$`)
	githubTree     = regexp.MustCompile(`^/tree/([^/]+)$`)
	errSyncGitHub  = errors.New("请填写仓库地址，或仓库里配置文件的地址")
	errSyncNoSetup = errors.New("还没有配置，请先完成首次设置")
	syncNow        = time.Now
)

func (e toolEnv) syncFile() string { return filepath.Join(e.data, "sync.json") }
func (e toolEnv) syncNext() string { return filepath.Join(e.data, "sync.next") }

func readSync(env toolEnv) syncState {
	var state syncState
	if data, err := os.ReadFile(env.syncFile()); err == nil {
		_ = json.Unmarshal(data, &state)
	}
	if state.Hours == 0 {
		state.Hours = defaultSyncHours
	}
	return state
}

func writeSync(env toolEnv, state syncState) error {
	data, err := marshalPlain(state)
	if err != nil {
		return err
	}
	return writeFileAtomic(env.syncFile(), "", append(data, '\n'), 0o600)
}

// scheduleSync 写下次同步的时间；关闭时删除
func scheduleSync(env toolEnv, state syncState, wait time.Duration) error {
	if !state.Enabled {
		if err := os.Remove(env.syncNext()); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
		return nil
	}
	next := strconv.FormatInt(syncNow().Add(wait).Unix(), 10) + "\n"
	return writeFileAtomic(env.syncNext(), "", []byte(next), 0o600)
}

func (s syncState) interval() time.Duration { return time.Duration(s.Hours) * time.Hour }

// normalizeSyncURL 把 GitHub 的仓库、分支、文件页面地址换成 raw 地址（仓库地址默认取 config.yaml），其他地址原样返回。
func normalizeSyncURL(value string) (string, error) {
	value = strings.TrimSpace(value)
	parsed, err := url.Parse(value)
	if err != nil || (parsed.Scheme != "https" && parsed.Scheme != "http") || parsed.Host == "" ||
		len(value) > 2048 || hasControl(value) || strings.ContainsAny(value, " \"\\") {
		return "", errors.New("地址无效（需要 https:// 开头）")
	}
	value, _, _ = strings.Cut(value, "#")
	bare, _, _ := strings.Cut(value, "?")
	switch strings.ToLower(parsed.Host) {
	case "raw.githubusercontent.com":
		// 浏览器里的 raw 地址带 ?token= 临时参数，很快失效
		return bare, nil
	case "github.com", "www.github.com":
	default:
		return value, nil
	}
	match := githubPage.FindStringSubmatch(bare)
	if match == nil {
		return "", errSyncGitHub
	}
	base := "https://raw.githubusercontent.com/" + match[1] + "/" + strings.TrimSuffix(match[2], ".git") + "/"
	rest := strings.TrimRight(match[3], "/")
	if rest == "" {
		return base + "HEAD/config.yaml", nil
	}
	if file := githubFile.FindStringSubmatch(rest); file != nil {
		return base + file[1], nil
	}
	if tree := githubTree.FindStringSubmatch(rest); tree != nil {
		return base + tree[1] + "/config.yaml", nil
	}
	return "", errSyncGitHub
}

// tokenAllowed：令牌只能直接发给目标网站，必须是 https，且不能套在镜像地址后面
func tokenAllowed(address string) error {
	rest, secure := strings.CutPrefix(address, "https://")
	if !secure {
		return errors.New("使用令牌时地址必须是 https")
	}
	if strings.Contains(rest, "http://") || strings.Contains(rest, "https://") {
		return errors.New("使用令牌时不能套用镜像地址，否则令牌会发给镜像站")
	}
	return nil
}

func syncHost(address string) string {
	parsed, err := url.Parse(address)
	if err != nil {
		return ""
	}
	return parsed.Scheme + "://" + strings.ToLower(parsed.Host)
}

func syncStatus(env toolEnv) (obj, error) {
	state := readSync(env)
	var next any
	if data, err := os.ReadFile(env.syncNext()); err == nil && state.Enabled {
		if value, err := strconv.ParseInt(strings.TrimSpace(string(data)), 10, 64); err == nil {
			next = value
		}
	}
	_, err := os.Stat(env.config())
	return okObj(field{"enabled", state.Enabled}, field{"url", state.URL}, field{"has_token", state.Token != ""},
		field{"hours", state.Hours}, field{"last", state.Last}, field{"next", next}, field{"has_config", err == nil}), nil
}

// localConfig 读取本机配置；还没有配置时提示先完成首次设置
func (e toolEnv) localConfig() (string, error) {
	data, err := os.ReadFile(e.config())
	if err == nil && len(data) > 0 {
		return string(data), nil
	}
	return "", errSyncNoSetup
}

// syncSet：令牌为空表示不改，clear_token 为真时删除；换到别的网站时旧令牌自动删除，不会发给新网站
func syncSet(env toolEnv, encoded string) (obj, error) {
	var input struct {
		Enabled    bool   `json:"enabled"`
		URL        string `json:"url"`
		Token      string `json:"token"`
		ClearToken bool   `json:"clear_token"`
		Hours      int    `json:"hours"`
	}
	data, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil || json.Unmarshal(data, &input) != nil {
		return nil, errors.New("设置格式无效")
	}
	state := readSync(env)
	next := syncState{Enabled: input.Enabled, Hours: input.Hours, Token: strings.TrimSpace(input.Token)}
	if strings.TrimSpace(input.URL) != "" {
		if next.URL, err = normalizeSyncURL(input.URL); err != nil {
			return nil, err
		}
	}
	if next.Enabled && next.URL == "" {
		return nil, errors.New("请先填写共用配置的地址")
	}
	if next.Hours == 0 {
		next.Hours = defaultSyncHours
	}
	if !slices.Contains(syncHours, next.Hours) {
		return nil, errors.New("同步间隔无效")
	}
	if next.Token != "" && !syncToken.MatchString(next.Token) {
		return nil, errors.New("令牌含有无效字符")
	}
	if next.Token == "" && !input.ClearToken && syncHost(next.URL) == syncHost(state.URL) {
		next.Token = state.Token
	}
	if next.Token != "" {
		if err := tokenAllowed(next.URL); err != nil {
			return nil, err
		}
	}
	// 地址没变时保留已应用的版本，换了地址就重新同步
	if next.URL == state.URL {
		next.SHA, next.FailedSHA, next.Last = state.SHA, state.FailedSHA, state.Last
	}
	if err := writeSync(env, next); err != nil {
		return nil, errors.New("保存设置失败")
	}
	if err := scheduleSync(env, next, next.interval()); err != nil {
		return nil, errors.New("保存设置失败")
	}
	return syncStatus(env)
}

// syncCurl 下载一次；config 是经标准输入传给 curl 的设置（含令牌）。返回 HTTP 状态码（测试可替换）
var syncCurl = func(dest, config string, args ...string) (int, error) {
	curl, err := curlPath()
	if err != nil {
		return 0, err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
	defer cancel()
	command := exec.CommandContext(ctx, curl, append([]string{"--disable", "-fsSL", "--connect-timeout", "10", "-m", "40",
		"--max-filesize", strconv.Itoa(maxShareSize), "-o", dest, "-w", "%{http_code}", "-K", "-"}, args...)...)
	command.Stdin = strings.NewReader(config)
	var out bytes.Buffer
	command.Stdout = &out
	err = command.Run()
	code, _ := strconv.Atoi(strings.TrimSpace(out.String()))
	return code, err
}

func syncDownload(env toolEnv, state syncState, dest string) ([]byte, error) {
	config := ""
	if state.Token != "" {
		if err := tokenAllowed(state.URL); err != nil {
			return nil, err
		}
		config = "proto = \"=https\"\nproto-redir = \"=https\"\nheader = \"Authorization: Bearer " + state.Token + "\"\n"
	}
	config += "url = \"" + state.URL + "\"\n"
	routes := [][]string{{"--noproxy", "*"}}
	if route, via := curlRoute(env); via == "proxy" {
		routes = [][]string{route, routes[0]}
	}
	var code int
	var err error
	defer os.Remove(dest)
	for _, route := range routes {
		os.Remove(dest)
		if code, err = syncCurl(dest, config, route...); err != nil {
			// 服务器已经给出明确答复时，换线路也一样
			if code == 401 || code == 403 || code == 404 {
				break
			}
			continue
		}
		data, readErr := os.ReadFile(dest)
		if readErr != nil || len(data) == 0 {
			return nil, errors.New("下载的文件为空")
		}
		if len(data) > maxShareSize {
			return nil, errors.New("文件过大（超过 4 MB）")
		}
		return data, nil
	}
	var exit *exec.ExitError
	switch {
	case code == 404:
		return nil, errors.New("找不到文件（404）：请检查地址；私有仓库还需要有读取权限的令牌")
	case (code == 401 || code == 403) && state.Token != "":
		return nil, errors.New("没有权限：令牌无效、已过期，或没有这个仓库的读取权限")
	case code == 401 || code == 403:
		return nil, errors.New("没有权限：需要填写访问令牌")
	case errors.As(err, &exit) && exit.ExitCode() == 63:
		return nil, errors.New("文件过大（超过 4 MB）")
	case code >= 400:
		return nil, fmt.Errorf("下载失败：服务器返回 %d", code)
	case errors.As(err, &exit):
		return nil, fmt.Errorf("下载失败：连不上服务器（curl %d）", exit.ExitCode())
	}
	return nil, fmt.Errorf("下载失败：%w", err)
}

func hashOf(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

// recordSync 记录结果；sha 为空表示没下载到内容
func recordSync(env toolEnv, sha string, last syncLast) error {
	state := readSync(env)
	last.Time = syncNow().Unix()
	state.Last = &last
	if sha != "" {
		state.FailedSHA = ""
		if last.OK {
			state.SHA = sha
		} else {
			state.FailedSHA = sha
		}
	}
	return writeSync(env, state)
}

func syncCommand(env toolEnv, args []string) (obj, error) {
	usage := errors.New("用法: sync.sh status|set B64|export|run [auto]")
	if len(args) == 0 {
		return nil, usage
	}
	switch action, args := args[0], args[1:]; {
	case action == "status" && len(args) == 0:
		return syncStatus(env)
	case action == "set" && len(args) == 1:
		return syncSet(env, args[0])
	case action == "export" && len(args) == 0:
		text, err := os.ReadFile(env.config())
		if err != nil {
			return nil, errSyncNoSetup
		}
		content, err := exportShared(string(text), env.data)
		if err != nil {
			return nil, err
		}
		return okObj(field{"content", content}), nil
	case action == "download" && (len(args) == 1 || len(args) == 2):
		return syncFetch(env, args[0], len(args) == 2)
	case action == "merge" && len(args) == 2:
		return syncMerge(env, args[0], args[1])
	case action == "record" && len(args) >= 2:
		data, err := os.ReadFile(args[0])
		if err != nil {
			return nil, err
		}
		last := syncLast{OK: args[1] == "ok"}
		if !last.OK {
			last.Error = strings.TrimSpace(strings.Join(args[2:], " "))
		}
		return okObj(), recordSync(env, hashOf(data), last)
	}
	return nil, usage
}

func syncFetch(env toolEnv, remote string, auto bool) (obj, error) {
	state := readSync(env)
	if state.URL == "" {
		return nil, errors.New("请先填写共用配置的地址")
	}
	if auto && !state.Enabled {
		return okObj(field{"unchanged", true}), nil
	}
	if _, err := env.localConfig(); err != nil {
		return nil, err
	}
	// 先排好下一次：中途被系统结束时不会每次巡检都重来
	if err := scheduleSync(env, state, state.interval()); err != nil {
		return nil, err
	}
	data, err := syncDownload(env, state, remote+".part")
	if err != nil {
		_ = scheduleSync(env, state, min(syncRetry, state.interval()))
		_ = recordSync(env, "", syncLast{Error: err.Error()})
		return nil, err
	}
	sha := hashOf(data)
	// 远端没有变化，或这个版本上次没能应用（保留当时的失败原因）时不再重试，避免反复重启服务
	if auto && sha == state.FailedSHA {
		return okObj(field{"unchanged", true}), nil
	}
	if auto && sha == state.SHA {
		return okObj(field{"unchanged", true}), recordSync(env, sha, syncLast{OK: true, Unchanged: true})
	}
	return okObj(field{"downloaded", true}), writeFileAtomic(remote, "", data, 0o600)
}

// syncMerge 在持有后台锁时调用
func syncMerge(env toolEnv, remote, out string) (obj, error) {
	data, err := os.ReadFile(remote)
	if err != nil {
		return nil, err
	}
	local, err := env.localConfig()
	if err != nil {
		return nil, err
	}
	merged, err := mergeShared(string(data), local, env.data)
	if err != nil {
		_ = recordSync(env, hashOf(data), syncLast{Error: err.Error()})
		return nil, err
	}
	if merged == local {
		return okObj(field{"unchanged", true}), recordSync(env, hashOf(data), syncLast{OK: true, Unchanged: true})
	}
	return okObj(field{"merged", true}), writeFileAtomic(out, "", []byte(merged), 0o600)
}
