// claude-tether bridge: a minimal Telegram control plane.
//
// It long-polls the Telegram Bot API, accepts commands from exactly one
// whitelisted user, and answers everyone else with silence. It launches no
// processes: /run writes a request file atomically and the supervisor picks it
// up. Incoming text is data — it is never passed to a shell.
//
// Dependency-free (standard library only). Config comes from the environment:
//
//	TETHER_BOT_TOKEN_FILE   file containing the bot token (required)
//	TETHER_ALLOWED_USER_ID  the one Telegram user id allowed to control it
//	TETHER_RUNTIME_DIR      where RUN_REQUEST / STOP / current-session live
package main

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

type config struct {
	token     string
	allowedID int64
	runtime   string
}

func loadConfig() (config, error) {
	var c config
	tf := os.Getenv("TETHER_BOT_TOKEN_FILE")
	if tf == "" {
		return c, fmt.Errorf("TETHER_BOT_TOKEN_FILE is not set")
	}
	b, err := os.ReadFile(tf)
	if err != nil {
		return c, fmt.Errorf("reading token: %w", err)
	}
	c.token = strings.TrimSpace(string(b))
	if c.token == "" {
		return c, fmt.Errorf("token file %s is empty", tf)
	}
	id, err := strconv.ParseInt(strings.TrimSpace(os.Getenv("TETHER_ALLOWED_USER_ID")), 10, 64)
	if err != nil {
		return c, fmt.Errorf("TETHER_ALLOWED_USER_ID must be a numeric id: %w", err)
	}
	c.allowedID = id
	c.runtime = os.Getenv("TETHER_RUNTIME_DIR")
	if c.runtime == "" {
		return c, fmt.Errorf("TETHER_RUNTIME_DIR is not set")
	}
	return c, nil
}

// --- Telegram (minimal) -----------------------------------------------------

type update struct {
	UpdateID int64 `json:"update_id"`
	Message  *struct {
		MessageID int64 `json:"message_id"`
		From      *struct {
			ID int64 `json:"id"`
		} `json:"from"`
		Chat *struct {
			ID int64 `json:"id"`
		} `json:"chat"`
		Text string `json:"text"`
	} `json:"message"`
}

type api struct {
	token  string
	client *http.Client
}

func (a *api) call(method string, params url.Values, out any) error {
	u := fmt.Sprintf("https://api.telegram.org/bot%s/%s", a.token, method)
	resp, err := a.client.PostForm(u, params)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(resp.Body)
	var env struct {
		OK          bool            `json:"ok"`
		Description string          `json:"description"`
		Result      json.RawMessage `json:"result"`
	}
	if err := json.Unmarshal(body, &env); err != nil {
		return err
	}
	if !env.OK {
		return fmt.Errorf("telegram: %s", env.Description)
	}
	if out != nil {
		return json.Unmarshal(env.Result, out)
	}
	return nil
}

func (a *api) getUpdates(offset int64) ([]update, error) {
	v := url.Values{}
	v.Set("timeout", "50")
	v.Set("offset", strconv.FormatInt(offset, 10))
	var ups []update
	err := a.call("getUpdates", v, &ups)
	return ups, err
}

func (a *api) send(chatID int64, text string) {
	v := url.Values{}
	v.Set("chat_id", strconv.FormatInt(chatID, 10))
	v.Set("text", text)
	_ = a.call("sendMessage", v, nil)
}

// --- Durable request/flag files (atomic temp + rename) ----------------------

func atomicWrite(path string, data []byte) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(filepath.Dir(path), ".tether-*")
	if err != nil {
		return err
	}
	name := tmp.Name()
	if _, err := tmp.Write(data); err != nil {
		tmp.Close()
		os.Remove(name)
		return err
	}
	if err := tmp.Close(); err != nil {
		os.Remove(name)
		return err
	}
	return os.Rename(name, path)
}

// --- Command handling -------------------------------------------------------

func (c config) handle(a *api, chatID int64, text string) {
	cmd := strings.Fields(strings.TrimSpace(text))
	if len(cmd) == 0 {
		return
	}
	switch cmd[0] {
	case "/run":
		req := map[string]any{
			"requested_at": time.Now().UTC().Format(time.RFC3339),
			"initiator":    "telegram",
		}
		data, _ := json.Marshal(req)
		if err := atomicWrite(filepath.Join(c.runtime, "RUN_REQUEST"), data); err != nil {
			a.send(chatID, "could not write the run request: "+err.Error())
			return
		}
		a.send(chatID, "accepted — the supervisor will pick this up. A start confirmation follows separately.")
	case "/status":
		if b, err := os.ReadFile(filepath.Join(c.runtime, "current-session")); err == nil {
			a.send(chatID, "current session: "+strings.TrimSpace(string(b)))
		} else {
			a.send(chatID, "no active session recorded")
		}
	case "/stop":
		if err := atomicWrite(filepath.Join(c.runtime, "STOP"), []byte(time.Now().UTC().Format(time.RFC3339))); err != nil {
			a.send(chatID, "could not set the stop flag: "+err.Error())
			return
		}
		a.send(chatID, "stop flag set — the current unit finishes, no new unit starts")
	default:
		a.send(chatID, "commands: /run  /status  /stop")
	}
}

func main() {
	c, err := loadConfig()
	if err != nil {
		fmt.Fprintln(os.Stderr, "config:", err)
		os.Exit(2)
	}
	a := &api{token: c.token, client: &http.Client{Timeout: 60 * time.Second}}
	fmt.Fprintln(os.Stderr, "tether bridge: polling; one whitelisted user, silence to everyone else")

	var offset int64
	for {
		ups, err := a.getUpdates(offset)
		if err != nil {
			// A failed poll must not kill the daemon; back off and retry.
			time.Sleep(3 * time.Second)
			continue
		}
		for _, u := range ups {
			offset = u.UpdateID + 1
			m := u.Message
			if m == nil || m.From == nil || m.Chat == nil {
				continue
			}
			// The whole access model: exactly one id, silence to all others.
			if m.From.ID != c.allowedID {
				continue
			}
			c.handle(a, m.Chat.ID, m.Text)
		}
	}
}
