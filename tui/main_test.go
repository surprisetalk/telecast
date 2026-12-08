package main

import (
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	tea "github.com/charmbracelet/bubbletea"
)

// run feeds msg to the model, then runs each returned command to completion and feeds its message back.
func run(m tea.Model, msg tea.Msg) tea.Model {
	m, cmd := m.Update(msg)
	if cmd == nil {
		return m
	}
	out := cmd()
	if out == nil {
		return m
	}
	return run(m, out)
}

func key(s string) tea.KeyMsg {
	if s == "enter" {
		return tea.KeyMsg{Type: tea.KeyEnter}
	}
	return tea.KeyMsg{Type: tea.KeyRunes, Runes: []rune(s)}
}

func TestBrowseAndPlay(t *testing.T) {
	var feedPath string
	site := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/search":
			if r.URL.Query().Get("q") != "tag:featured" {
				http.Error(w, "bad q", 400)
				return
			}
			w.Write([]byte(`[{"title":"One","rss":"https://one.test/feed.xml"},{"title":"Two","rss":"https://two.test/a b.xml"}]`))
		default:
			feedPath = r.URL.EscapedPath()
			w.Write([]byte(`[{"title":"Ep1","src":"https://cdn.test/ep1.mp3","link":null},{"title":"Ep2","src":"https://cdn.test/ep2.mp3","link":null}]`))
		}
	}))
	defer site.Close()

	dir := t.TempDir()
	record := filepath.Join(dir, "args")
	script := "#!/bin/sh\necho \"$@\" > " + record + "\n"
	if err := os.WriteFile(filepath.Join(dir, "mpv"), []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir+":"+os.Getenv("PATH"))

	var m tea.Model = model{
		base: site.URL,
		exec: func(c *exec.Cmd, cb tea.ExecCallback) tea.Cmd {
			return func() tea.Msg { return cb(c.Run()) }
		},
	}
	m = run(m, m.Init()())
	m = run(m, key("j"))     // channel Two
	m = run(m, key("enter")) // open it
	m = run(m, key("j"))     // Ep2
	m = run(m, key("enter")) // play

	if got := m.(model).err; got != nil {
		t.Fatalf("expected no error, received %v", got)
	}
	if want := "/episodes/https%3A%2F%2Ftwo.test%2Fa%20b.xml"; feedPath != want {
		t.Fatalf("expected feed path %s, received %s", want, feedPath)
	}
	args, err := os.ReadFile(record)
	if err != nil {
		t.Fatalf("expected fake mpv to run, received %v", err)
	}
	if got := strings.TrimSpace(string(args)); got != "-- https://cdn.test/ep2.mp3" {
		t.Fatalf("expected mpv args -- https://cdn.test/ep2.mp3, received %q", got)
	}
}

func chs(titles ...string) channelsMsg {
	var m channelsMsg
	for _, t := range titles {
		m.channels = append(m.channels, channel{t, t})
	}
	return m
}

// A late answer for a feed the user left must not touch the screen they are on: not on the channel list, not in another feed.
func TestStaleFeed(t *testing.T) {
	var tm tea.Model = model{}
	tm, _ = tm.Update(chs("a", "b"))
	tm, _ = tm.Update(key("enter")) // open a
	tm, _ = tm.Update(key("esc"))
	tm, _ = tm.Update(episodesMsg{open: 1, err: errors.New("boom")})
	if got := tm.(model).err; got != nil {
		t.Fatalf("expected no error from stale feed a on the channel list, received %v", got)
	}
	tm, _ = tm.Update(key("j"))
	tm, _ = tm.Update(key("enter")) // open b
	tm, _ = tm.Update(episodesMsg{open: 1, eps: []episode{{"from a", "https://a.test/x"}}, err: errors.New("boom")})
	if got := tm.(model); len(got.episodes) != 0 || got.err != nil {
		t.Fatalf("expected no episodes and no error from stale feed a while b loads, received %d episodes and error %v", len(got.episodes), got.err)
	}
}

// Open a, esc, open a starts two fetches of one feed. Only the answer for the latest open may change the view: the earlier answer
// can list more episodes, and the cursor then points past the list of the later answer.
func TestStaleOpenOfSameFeed(t *testing.T) {
	n := 0
	site := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		n++
		if n == 1 {
			w.Write([]byte(`[{"title":"E1","src":"https://x.test/1"},{"title":"E2","src":"https://x.test/2"},{"title":"E3","src":"https://x.test/3"}]`))
			return
		}
		w.Write([]byte(`[{"title":"E1","src":"https://x.test/1"}]`))
	}))
	defer site.Close()
	var played string
	var tm tea.Model = model{base: site.URL, exec: func(c *exec.Cmd, cb tea.ExecCallback) tea.Cmd {
		played = c.Args[len(c.Args)-1]
		return func() tea.Msg { return cb(nil) }
	}}
	tm, _ = tm.Update(channelsMsg{channels: []channel{{"a", "https://a.test/f"}}})
	tm, first := tm.Update(key("enter"))
	tm, _ = tm.Update(key("esc"))
	tm, second := tm.Update(key("enter"))
	tm, _ = tm.Update(first())
	tm, _ = tm.Update(key("j"))
	tm, _ = tm.Update(key("j"))
	tm, _ = tm.Update(second())
	tm = run(tm, key("enter"))
	if got := tm.(model); len(got.episodes) != 1 || got.err != nil || played != "https://x.test/1" {
		t.Fatalf("expected 1 episode from the latest open and E1 played, received %d episodes, error %v, played %q", len(got.episodes), got.err, played)
	}
}

// Raw feed data reaches the model only through the decoder. A bad title or src is counted, never shown or played.
func TestDecodeEpisodes(t *testing.T) {
	msg := feedFrom(t, `[
{"title":"Café","src":"https://cdn.test/a.mp3","link":"https://a.test/a"},
{"title":"page link","src":null,"link":"https://a.test/ep"},
{"title":"option","src":"--script=/tmp/x.lua","link":null},
{"title":"file","src":"file:///etc/passwd","link":null},
{"title":"nohost","src":"http://:80/x","link":null},
{"title":"none","src":null,"link":null},
{"title":"C1\u0085CSI","src":"https://cdn.test/b.mp3","link":null}
]`).(episodesMsg)
	want := []episode{{"Café", "https://cdn.test/a.mp3"}, {"page link", "https://a.test/ep"}}
	if msg.err != nil || !reflect.DeepEqual(msg.eps, want) || msg.bad != 5 {
		t.Fatalf("expected episodes %v and 5 failures, received %+v", want, msg)
	}
	if bad := feedFrom(t, `{"error":"x"}`).(episodesMsg); bad.err == nil || !strings.Contains(bad.err.Error(), "JSON array of episodes") {
		t.Fatalf("expected a JSON array error, received %+v", bad)
	}
	if big := feedFrom(t, "["+strings.Repeat(" ", 50<<20)+"]").(episodesMsg); big.err == nil || !strings.Contains(big.err.Error(), "at most 50 MiB") {
		t.Fatalf("expected a size limit error, received %v", big.err)
	}
}

// Channels from /search get the same check, and the count shows under the list.
func TestDecodeChannels(t *testing.T) {
	site := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Write([]byte(`[{"title":"ok","rss":"https://a.test/f"},{"title":"a\u001b[2Jb","rss":"https://a.test/g"},{"title":"file","rss":"file:///x"},{"title":"","rss":"https://a.test/h"}]`))
	}))
	defer site.Close()
	m := model{base: site.URL}
	tm := run(m, m.Init()())
	v := tm.View()
	if got := tm.(model).channels; !reflect.DeepEqual(got, []channel{{"ok", "https://a.test/f"}}) || !strings.Contains(v, "3 items failed to decode") || strings.Contains(v, "\x1b") {
		t.Fatalf("expected one channel and a 3-failure line, received %+v\n%q", got, v)
	}
}

// A failed /search leaves the list empty. Esc there must not hide the reason. Errors may quote server text: an escape sequence in
// one must not reach the terminal.
func TestEscKeepsChannelError(t *testing.T) {
	site := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { http.Error(w, "down\x1b[2J", 500) }))
	defer site.Close()
	m := model{base: site.URL}
	tm := run(m, m.Init()())
	tm, _ = tm.Update(key("esc"))
	if v := tm.View(); !strings.Contains(v, "expected status 200") || strings.ContainsAny(v, "\x1b\x07") {
		t.Fatalf("expected the /search error to stay after esc, with no control characters, received:\n%q", v)
	}
}

func feedFrom(t *testing.T, body string) tea.Msg {
	site := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.Write([]byte(body)) }))
	t.Cleanup(site.Close)
	return model{base: site.URL}.fetchEpisodes(channel{RSS: "r"}, 0)()
}

// A list taller than the terminal must keep the cursor row on screen. The failure count takes two lines, and the list must still fit
// with it and an error showing. An error wider than the terminal must wrap, so its end shows.
func TestViewScrollsToCursor(t *testing.T) {
	var titles []string
	for i := 0; i < 50; i++ {
		titles = append(titles, fmt.Sprintf("ch%d", i))
	}
	chans := chs(titles...).channels
	long := errors.New("expected status 200 from https://telecast.company/search?q=tag%3Afeatured, received 500: the server is down, retry later")
	for _, c := range []struct {
		m             model
		width, height int
	}{
		{model{channels: chans}, 80, 8},
		{model{channels: chans, badChs: 3, err: errors.New("boom")}, 80, 12},
		{model{channels: chans, err: long}, 40, 12},
	} {
		var tm tea.Model = c.m
		tm, _ = tm.Update(tea.WindowSizeMsg{Width: c.width, Height: c.height})
		for i := 0; i < 30; i++ {
			tm, _ = tm.Update(key("j"))
		}
		v := tm.View()
		// bubbletea splits the view on "\n", drops the top lines past the height, and cuts each line at the width. A trailing "\n"
		// counts as a line. The test text is ASCII, so len is the width.
		lines := strings.Split(v, "\n")
		if n := len(lines); n > c.height || !strings.HasPrefix(v, "telecast: featured\n") || !strings.Contains(v, "> ch30\n") {
			t.Fatalf("expected at most %d lines with title and cursor row ch30, received %d lines:\n%s", c.height, n, v)
		}
		for _, l := range lines {
			if len(l) > c.width {
				t.Fatalf("expected each line within %d columns, received %d columns: %q\n%s", c.width, len(l), l, v)
			}
		}
		if c.m.err == long && !strings.Contains(v, "later") {
			t.Fatalf("expected the end of the error to show, received:\n%s", v)
		}
	}
}

// mpv failing must say what was expected and what to do.
func TestPlayErrorHasContext(t *testing.T) {
	var tm tea.Model = model{exec: func(c *exec.Cmd, cb tea.ExecCallback) tea.Cmd {
		return func() tea.Msg { return cb(errors.New("exit status 2")) }
	}}
	tm, _ = tm.Update(chs("a"))
	tm, _ = tm.Update(key("enter"))
	tm, _ = tm.Update(episodesMsg{open: 1, eps: []episode{{"E", "https://x.test/a.mp3"}}})
	tm = run(tm, key("enter"))
	if got := tm.(model).err; got == nil || !strings.Contains(got.Error(), "https://x.test/a.mp3") {
		t.Fatalf("expected an error naming the src, received %v", got)
	}
	mm := tm.(model)
	mm.exec = func(c *exec.Cmd, cb tea.ExecCallback) tea.Cmd {
		return func() tea.Msg { return cb(nil) }
	}
	tm = run(mm, key("enter"))
	if got := tm.(model).err; got != nil {
		t.Fatalf("expected a good play to clear the old mpv error, received %v", got)
	}
}

func TestViewEmptyListSmallTerminal(t *testing.T) {
	var tm tea.Model = model{}
	tm, _ = tm.Update(tea.WindowSizeMsg{Width: 80, Height: 5})
	tm.View()
}
