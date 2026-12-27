package main

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"os"
	"strings"
	"testing"
	"time"
)

func TestNormalizeSyncURL(t *testing.T) {
	const raw = "https://raw.githubusercontent.com/o/r/"
	for input, want := range map[string]string{
		"https://github.com/o/r":                                       raw + "HEAD/config.yaml",
		" https://github.com/o/r.git/":                                 raw + "HEAD/config.yaml",
		"https://www.github.com/o/r/blob/main/dir/a.yaml?plain=1#L3":   raw + "main/dir/a.yaml",
		"https://github.com/o/r/raw/main/a.yaml":                       raw + "main/a.yaml",
		"https://github.com/o/r/tree/dev":                              raw + "dev/config.yaml",
		"https://raw.githubusercontent.com/o/r/main/a.yaml?token=TEMP": raw + "main/a.yaml",
		"https://dav.example.com/a.yaml?x=1":                           "https://dav.example.com/a.yaml?x=1",
		"https://gh-proxy.com/https://github.com/o/r/raw/main/a.yaml":  "https://gh-proxy.com/https://github.com/o/r/raw/main/a.yaml",
	} {
		if got, err := normalizeSyncURL(input); err != nil || got != want {
			t.Errorf("%q → %q, %v；应为 %q", input, got, err, want)
		}
	}
	for _, bad := range []string{"", "ftp://x", "https://", "https://github.com/o", "https://github.com/o/r/issues", "https://x/a\" b"} {
		if got, err := normalizeSyncURL(bad); err == nil {
			t.Errorf("应当拒绝 %q，却得到 %q", bad, got)
		}
	}
}

func syncSetJSON(t *testing.T, env toolEnv, input map[string]any) (string, error) {
	t.Helper()
	data, _ := json.Marshal(input)
	result, err := syncSet(env, base64.StdEncoding.EncodeToString(data))
	text, _ := marshalPlain(result)
	return string(text), err
}

func TestSyncSettings(t *testing.T) {
	env := toolEnv{data: t.TempDir()}
	for _, bad := range []map[string]any{
		{"enabled": true, "url": ""},
		{"url": "http://nas.local/a.yaml", "token": "tok"},
		{"url": "https://gh-proxy.com/https://raw.githubusercontent.com/o/r/main/a.yaml", "token": "tok"},
		{"url": "https://github.com/o/r", "token": "a\"b"},
		{"url": "https://github.com/o/r", "hours": 5},
	} {
		if out, err := syncSetJSON(t, env, bad); err == nil {
			t.Errorf("应当拒绝 %v，却得到 %s", bad, out)
		}
	}
	out, err := syncSetJSON(t, env, map[string]any{"enabled": true, "url": "https://github.com/o/r", "token": "ghp_TOKEN", "hours": 12})
	if err != nil || strings.Contains(out, "ghp_TOKEN") || !strings.Contains(out, `"has_token":true`) {
		t.Fatalf("保存设置：%s %v", out, err)
	}
	if _, err := os.Stat(env.syncNext()); err != nil {
		t.Fatal("开启后应当写入下次同步时间")
	}
	if _, err = syncSetJSON(t, env, map[string]any{"url": "https://github.com/o/r"}); err != nil || readSync(env).Token != "ghp_TOKEN" {
		t.Fatal("令牌留空应当保持不变")
	}
	if _, err := os.Stat(env.syncNext()); err == nil {
		t.Fatal("关闭后应当删除下次同步时间")
	}
	if _, err = syncSetJSON(t, env, map[string]any{"url": "https://dav.example.com/a.yaml"}); err != nil || readSync(env).Token != "" {
		t.Fatal("换网站时不能沿用旧令牌")
	}
}

func TestSyncDownload(t *testing.T) {
	env := toolEnv{data: t.TempDir()}
	os.WriteFile(env.config(), []byte("mixed-port: 7890\nrules: [\"MATCH,DIRECT\"]\n"), 0o600)
	if _, err := syncSetJSON(t, env, map[string]any{"enabled": true, "url": "https://github.com/o/r", "token": "ghp_TOKEN"}); err != nil {
		t.Fatal(err)
	}
	old, oldNow := syncCurl, syncNow
	defer func() { syncCurl, syncNow = old, oldNow }()
	now := time.Unix(1_800_000_000, 0)
	syncNow = func() time.Time { return now }
	remote := env.data + "/remote"
	calls, body := 0, "rules: [\"MATCH,DIRECT\"]\n"
	syncCurl = func(dest, config string, args ...string) (int, error) {
		calls++
		if !strings.Contains(config, "Bearer ghp_TOKEN") || !strings.Contains(config, `proto = "=https"`) || strings.Contains(strings.Join(args, " "), "ghp_TOKEN") {
			t.Errorf("令牌应当经标准输入传给 curl：%q %q", config, args)
		}
		if calls == 1 {
			return 0, errors.New("代理不通")
		}
		return 200, os.WriteFile(dest, []byte(body), 0o600)
	}
	// 本机代理不通时改为直连
	if _, err := syncFetch(env, remote, true); err != nil || calls != 2 {
		t.Fatalf("下载失败：%v，请求 %d 次", err, calls)
	}
	if data, _ := os.ReadFile(remote); string(data) != body {
		t.Fatalf("下载内容不对：%q", data)
	}
	sha := hashOf([]byte(body))
	check := func(ok bool, wantFile bool, name string) {
		t.Helper()
		os.Remove(remote)
		_ = recordSync(env, sha, syncLast{OK: ok, Error: "原因"})
		if _, err := syncFetch(env, remote, true); err != nil {
			t.Fatal(err)
		}
		if _, err := os.Stat(remote); (err == nil) != wantFile {
			t.Errorf("%s：是否重新下载 = %v", name, err == nil)
		}
	}
	check(true, false, "已应用的版本")
	check(false, false, "上次没能应用的版本")
	if last := readSync(env).Last; last.OK || last.Error != "原因" {
		t.Errorf("应当保留上次的失败原因：%+v", last)
	}
	if _, err := syncFetch(env, remote, false); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(remote); err != nil {
		t.Error("手动同步应当重试")
	}
	// 没有权限时不再换线路，半小时后重试
	syncCurl = func(string, string, ...string) (int, error) { calls++; return 404, errors.New("exit 22") }
	calls = 0
	if _, err := syncFetch(env, remote, true); err == nil || !strings.Contains(err.Error(), "404") || calls != 1 {
		t.Errorf("404 的处理不对：%v，请求 %d 次", err, calls)
	}
	if next, _ := os.ReadFile(env.syncNext()); strings.TrimSpace(string(next)) != "1800001800" {
		t.Errorf("失败后应当半小时后重试：%s", next)
	}
}
