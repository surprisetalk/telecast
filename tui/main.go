package main

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"strings"
	"time"
	"unicode"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/charmbracelet/x/ansi"
)

// channel and episode are checked records. Only the fetch loops build them, after cleanTitle and isHTTP pass.
type channel struct{ Title, RSS string }

type episode struct{ Title, Src string }

type rawChannel struct {
	Title string `json:"title"`
	RSS   string `json:"rss"`
}

// rss.ts on the server parsed these. A YouTube entry has no src, only a page link. src and link are https: rss.ts rewrites http to https
// and drops other schemes, so an enclosure it drops looks like no enclosure.
// REVIEW: Trust rss.ts's https rewrite, as the web app does. Alternative: play the http URL as the feed wrote it. It needs a field rss.ts
// does not keep, and a host with no TLS is rare.
type rawEpisode struct {
	Title string  `json:"title"`
	Src   *string `json:"src"`
	Link  *string `json:"link"`
}

// Feeds are untrusted. mpv opens local paths and exotic protocols, so only http(s) passes.
func isHTTP(s string) bool {
	u, err := url.Parse(s)
	return err == nil && (u.Scheme == "http" || u.Scheme == "https") && u.Hostname() != ""
}

// Escape sequences in feed text would run on the terminal, so a title with a control character fails.
func cleanTitle(s string) (string, bool) {
	s = strings.TrimSpace(s)
	return s, s != "" && strings.IndexFunc(s, unicode.IsControl) < 0
}

type model struct {
	base     string
	exec     func(*exec.Cmd, tea.ExecCallback) tea.Cmd
	channels []channel
	episodes []episode
	badChs   int      // channels that failed to decode
	badEps   int      // episodes of the picked channel that failed to decode
	opens    int      // channel opens so far; the latest one names the fetch that the view waits for
	picked   *channel // nil while the channel list shows
	cursor   int
	err      error
	width    int // 0 until the terminal reports its size
	height   int // 0 until the terminal reports its size
}

type channelsMsg struct {
	channels []channel
	bad      int
	err      error
}

// open names the channel open that asked, so a late answer or error for an open the user left is dropped.
// NOTE: Key the answer by open count. Alternative: key it by feed URL. Then open a, esc, open a accepts both answers, and the earlier
// answer can list more episodes than the view ends with.
type episodesMsg struct {
	open int
	eps  []episode
	bad  int
	err  error
}
type playedMsg struct{ err error }

// NOTE: Wait 30 s, longer than the server's 15 s feed fetch timeout plus its budget waits, so a slow feed shows the server's timeout
// error. Alternative: 15 s. The TUI then cuts first and blames the network.
var client = &http.Client{Timeout: 30 * time.Second}

func get(u string) ([]byte, error) {
	res, err := client.Get(u)
	if err != nil {
		return nil, fmt.Errorf("expected GET %s to answer, received %w. Check the network.", u, err)
	}
	defer res.Body.Close()
	const maxBody = 50 << 20
	// Read one byte past the cap, so a body over the cap fails instead of truncating into a vague JSON error.
	body, err := io.ReadAll(io.LimitReader(res.Body, maxBody+1))
	if err != nil {
		return nil, fmt.Errorf("expected the body of %s, received %w. Check the network.", u, err)
	}
	if res.StatusCode != 200 {
		return nil, fmt.Errorf("expected status 200 from %s, received %d: %.200s. Check the server log for this URL.", u, res.StatusCode, body)
	}
	if len(body) > maxBody {
		return nil, fmt.Errorf("expected a body of at most 50 MiB from %s, received more. The server answer is too large: check what the server returns for this URL.", u)
	}
	return body, nil
}

func (m model) Init() tea.Cmd {
	return func() tea.Msg {
		body, err := get(m.base + "/search?q=" + url.QueryEscape("tag:featured"))
		if err != nil {
			return channelsMsg{err: err}
		}
		var raw []rawChannel
		if err := json.Unmarshal(body, &raw); err != nil {
			return channelsMsg{err: fmt.Errorf("expected a JSON array of channels from /search, received %w. Check that the server runs the current server.ts.", err)}
		}
		var msg channelsMsg
		for _, r := range raw {
			if t, ok := cleanTitle(r.Title); ok && isHTTP(r.RSS) {
				msg.channels = append(msg.channels, channel{t, r.RSS})
			} else {
				msg.bad++
			}
		}
		return msg
	}
}

func (m model) fetchEpisodes(c channel, open int) tea.Cmd {
	return func() tea.Msg {
		// server.ts decodes the path with decodeURIComponent, which keeps "+", so a space goes as %20.
		body, err := get(m.base + "/episodes/" + strings.ReplaceAll(url.QueryEscape(c.RSS), "+", "%20"))
		if err != nil {
			return episodesMsg{open: open, err: err}
		}
		var raw []rawEpisode
		if err := json.Unmarshal(body, &raw); err != nil {
			return episodesMsg{open: open, err: fmt.Errorf("expected a JSON array of episodes from /episodes/ for %s, received %w. Check that the server runs the current server.ts.", c.RSS, err)}
		}
		msg := episodesMsg{open: open}
		// REVIEW: An item that fails is dropped and counted under the list. Alternative: show it with the bad characters replaced. It hides which feeds are broken.
		for _, r := range raw {
			// REVIEW: Play the enclosure URL, else the page link (mpv hands YouTube links to yt-dlp). Alternative: skip episodes without an enclosure. It hides every YouTube channel.
			src := ""
			if r.Src != nil {
				src = *r.Src
			} else if r.Link != nil {
				src = *r.Link
			}
			if t, ok := cleanTitle(r.Title); ok && isHTTP(src) {
				msg.eps = append(msg.eps, episode{t, src})
			} else {
				msg.bad++
			}
		}
		return msg
	}
}

func (m model) rows() int {
	if m.picked == nil {
		return len(m.channels)
	}
	return len(m.episodes)
}

func (m model) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg := msg.(type) {
	case tea.WindowSizeMsg:
		m.width, m.height = msg.Width, msg.Height
	case channelsMsg:
		m.channels, m.badChs, m.err = msg.channels, msg.bad, msg.err
	case episodesMsg:
		if m.picked != nil && m.opens == msg.open {
			m.episodes, m.badEps, m.err = msg.eps, msg.bad, msg.err
		}
	case playedMsg:
		m.err = msg.err
	case tea.KeyMsg:
		switch msg.String() {
		case "q", "ctrl+c":
			return m, tea.Quit
		case "up", "k":
			if m.cursor > 0 {
				m.cursor--
			}
		case "down", "j":
			if m.cursor < m.rows()-1 {
				m.cursor++
			}
		case "esc", "left", "h":
			if m.picked == nil {
				return m, nil
			}
			m.picked, m.episodes, m.badEps, m.cursor, m.err = nil, nil, 0, 0, nil
		case "enter", "right", "l":
			if m.rows() == 0 {
				return m, nil
			}
			if m.picked == nil {
				c := m.channels[m.cursor]
				m.picked, m.cursor, m.opens = &c, 0, m.opens+1
				return m, m.fetchEpisodes(c, m.opens)
			}
			src := m.episodes[m.cursor].Src
			return m, m.exec(exec.Command("mpv", "--", src), func(err error) tea.Msg {
				if err != nil {
					err = fmt.Errorf("expected mpv to play %s, received %w. Check that mpv is installed and the URL works", src, err)
				}
				return playedMsg{err}
			})
		}
	}
	return m, nil
}

func (m model) View() string {
	var b strings.Builder
	var titles []string
	bad := m.badChs
	if m.picked == nil {
		b.WriteString("telecast: featured\n\n")
		for _, c := range m.channels {
			titles = append(titles, c.Title)
		}
	} else {
		b.WriteString(m.picked.Title + "\n\n")
		bad = m.badEps
		for _, e := range m.episodes {
			titles = append(titles, e.Title)
		}
	}
	reserved := 4
	var e string
	if m.err != nil {
		// Replace every control character. Errors may quote feed or server text.
		e = "error: " + strings.Map(func(r rune) rune {
			if unicode.IsControl(r) {
				return ' '
			}
			return r
		}, m.err.Error())
		// bubbletea cuts each line at the terminal width, so a long error would lose what it received and its fix.
		if m.width > 0 {
			e = ansi.Wrap(e, m.width, "")
		}
		reserved += 2 + strings.Count(e, "\n")
	}
	// 4 lines of header and footer stay, plus 2 and the wrapped lines for an error, and 2 for the failure count; the rest scrolls with the cursor.
	if bad > 0 {
		reserved += 2
	}
	lo, hi := 0, len(titles)
	if h := max(m.height-reserved, 1); m.height > 0 && h < hi {
		lo = min(max(m.cursor-h/2, 0), len(titles)-h)
		hi = lo + h
	}
	for i := lo; i < hi; i++ {
		cur := "  "
		if i == m.cursor {
			cur = "> "
		}
		b.WriteString(cur + titles[i] + "\n")
	}
	if bad > 0 {
		fmt.Fprintf(&b, "\n%d items failed to decode (bad title or non-http(s) URL)\n", bad)
	}
	if m.err != nil {
		b.WriteString("\n" + e + "\n")
	}
	b.WriteString("\nenter play/open, esc back, q quit")
	return b.String()
}

func main() {
	m := model{base: "https://telecast.company", exec: tea.ExecProcess}
	if _, err := tea.NewProgram(m).Run(); err != nil {
		fmt.Fprintln(os.Stderr, "tui:", err)
		os.Exit(1)
	}
}
