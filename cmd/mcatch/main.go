// Command mcatch runs the listener, relay, boot service and test clients.
package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"mailcatcher/internal/agent"
	"mailcatcher/internal/push"
	"mailcatcher/internal/server"
	"mailcatcher/internal/service"
	"mailcatcher/internal/update"
)

const usage = `Mailcatcher
  mcatch serve [--smtp 127.0.0.1:1025] [--http 127.0.0.1:1080]
  mcatch relay [--http 127.0.0.1:1081] [--cert cert.pem --key key.pem]
  mcatch version
  mcatch service install --name NAME [--mode listener|relay] [--auto-update] [--dry-run]
  mcatch service check|update|enable-updates|disable-updates [--mode listener|relay] [--dry-run]
  mcatch service enable-management|disable-management [--dry-run]
  mcatch link [--url FLEET] [--name NAME] [--data-dir DIR]
  mcatch pair --url https://relay.example.test [--name NAME]
  mcatch unpair [--data-dir DIR]
  mcatch status [--relay] [--https] [--tls-name HOST]
  mcatch approve --code 123456
  mcatch devices [--revoke ID]
  mcatch notifications init --url PROJECT_ORIGIN --project-id ID [--environment production] [--data-dir DIR]
  mcatch notifications check [--data-dir DIR]
  mcatch run --project PROJECT --name TEST -- COMMAND [ARG ...]
  mcatch list|wait|inspect|check|compare|tag|fix|mcp
  mcatch agent-access enable|disable|status

Use --data-dir DIR with the server and its local administration commands.
Use 'mcatch COMMAND --help' for command options.
`

func main() { os.Exit(run(os.Args[1:])) }
func run(args []string) int {
	if len(args) == 0 {
		fmt.Print(usage)
		return 0
	}
	switch args[0] {
	case "version", "--version":
		fmt.Println(update.Version)
		return 0
	case "app-update":
		return appUpdate(args[1:])
	case "help", "-h", "--help":
		fmt.Print(usage)
		return 0
	case "run", "wait", "inspect", "list", "check", "compare", "tag", "mcp", "fix", "agent-access":
		return agent.Main(args)
	case "service":
		return service.Main(args[1:])
	case "serve", "relay", "status", "devices", "link", "pair", "unpair", "approve", "notifications":
		if err := command(args[0], args[1:]); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				return 0
			}
			fmt.Fprintln(os.Stderr, "mcatch:", err)
			return 1
		}
		return 0
	default:
		fmt.Fprint(os.Stderr, usage)
		return 2
	}
}
func command(cmd string, args []string) error {
	if cmd == "notifications" {
		return notifications(args, os.Stdout)
	}
	fs := flag.NewFlagSet(cmd, flag.ContinueOnError)
	c := server.Config{Relay: cmd == "relay" || cmd == "devices" || cmd == "approve"}
	fs.StringVar(&c.Dir, "data-dir", "", "private state directory (default ~/.mcatch/listener or ~/.mcatch/relay)")
	fs.StringVar(&c.HTTP, "http", "", "HTTP host:port (default loopback, port 1080 on listener, 1081 on relay)")
	var target, code, revoke, tlsName, ca string
	var https bool
	start := cmd == "serve" || cmd == "relay"
	if start {
		hostname, _ := os.Hostname()
		fs.StringVar(&c.Name, "name", hostname, "display name")
		fs.DurationVar(&c.Retention, "retention", 24*time.Hour, "keep messages for this duration")
		if c.Relay {
			fs.StringVar(&c.Cert, "cert", "", "TLS certificate chain PEM")
			fs.StringVar(&c.Key, "key", "", "TLS private key PEM")
		} else {
			fs.StringVar(&c.SMTP, "smtp", "127.0.0.1:1025", "loopback SMTP host:port")
		}
	} else {
		if cmd != "pair" && cmd != "link" && cmd != "unpair" {
			fs.BoolVar(&https, "https", false, "use HTTPS on the local administration port")
			fs.StringVar(&tlsName, "tls-name", "", "verify this TLS hostname when connecting to the local port (implies --https)")
			fs.StringVar(&ca, "ca", "", "trusted private CA PEM for the local HTTPS connection (implies --https)")
			fs.BoolVar(&c.Relay, "relay", c.Relay, "administer relay instead of listener")
		}
		switch cmd {
		case "pair", "link":
			fs.StringVar(&target, "url", "", "relay HTTPS origin")
			fs.StringVar(&c.Name, "name", "", "workstation display name")
		case "approve":
			fs.StringVar(&code, "code", "", "six-digit code displayed on the requesting device")
		case "devices":
			fs.StringVar(&revoke, "revoke", "", "revoke the device with this ID")
		}
	}
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 0 {
		return errors.New("unexpected positional argument")
	}
	mode := "listener"
	addr := "127.0.0.1:1080"
	if c.Relay {
		mode = "relay"
		addr = "127.0.0.1:1081"
	}
	if c.HTTP == "" {
		c.HTTP = addr
	}
	if cmd == "link" && c.Dir == "" {
		c.Dir = service.ListenerDirectory()
	}
	if c.Dir == "" {
		home, err := os.UserHomeDir()
		if err != nil {
			return err
		}
		c.Dir = filepath.Join(home, ".mcatch", mode)
	}
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	if start {
		if c.Retention <= 0 {
			return errors.New("retention must be positive")
		}
		if m := service.ListenerManagement(c.Dir); m != nil && !c.Relay {
			c.Manage = m
		}
		s, err := server.Open(c)
		if err != nil {
			return err
		}
		protocol := "http"
		if c.Cert != "" {
			protocol = "https"
		}
		fmt.Fprintf(os.Stderr, "Mailcatcher %s %q  %s://%s\n", mode, c.Name, protocol, s.Address())
		if !c.Relay {
			fmt.Fprintln(os.Stderr, "SMTP", s.SMTPAddress())
		}
		return s.Serve(ctx)
	}
	key, err := os.ReadFile(filepath.Join(c.Dir, "owner.token"))
	if err != nil {
		return fmt.Errorf("read owner token (check --data-dir): %w", err)
	}
	host, _, err := net.SplitHostPort(c.HTTP)
	if err != nil || !net.ParseIP(host).IsLoopback() {
		return errors.New("admin commands require loopback IP:port")
	}
	base := "http://" + c.HTTP
	client := &http.Client{Timeout: 30 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	if https || tlsName != "" || ca != "" {
		base = "https://" + c.HTTP
		config := &tls.Config{ServerName: tlsName, MinVersion: tls.VersionTLS12}
		if ca != "" {
			pem, err := os.ReadFile(ca)
			if err != nil {
				return err
			}
			config.RootCAs = x509.NewCertPool()
			if !config.RootCAs.AppendCertsFromPEM(pem) {
				return errors.New("could not read a CA certificate from --ca")
			}
		}
		client.Transport = &http.Transport{TLSClientConfig: config}
		defer client.CloseIdleConnections()
	}
	call := func(method, endpoint string, body, out any) error {
		var buf bytes.Buffer
		if body != nil {
			if err := json.NewEncoder(&buf).Encode(body); err != nil {
				return err
			}
		}
		req, err := http.NewRequestWithContext(ctx, method, base+"/v1/"+endpoint, &buf)
		if err != nil {
			return err
		}
		req.Header.Set("Authorization", "Bearer "+strings.TrimSpace(string(key)))
		req.Header.Set("Content-Type", "application/json")
		resp, err := client.Do(req)
		if err != nil {
			return err
		}
		defer resp.Body.Close()
		if resp.StatusCode < 200 || resp.StatusCode >= 300 {
			var failure struct{ Error string }
			json.NewDecoder(io.LimitReader(resp.Body, 4096)).Decode(&failure)
			return fmt.Errorf("%s %s", resp.Status, failure.Error)
		}
		if out != nil {
			return json.NewDecoder(io.LimitReader(resp.Body, 2<<20)).Decode(out)
		}
		return nil
	}
	switch cmd {
	case "unpair":
		if err := call("DELETE", "listener/pair", nil, nil); err != nil {
			return err
		}
		fmt.Println("Stopped uploads. Local mail is retained. The listener will retire its grant when the relay is reachable.")
		return nil
	case "pair", "link":
		if cmd == "link" && target == "" {
			file, err := os.ReadFile(filepath.Join(c.Dir, "fleet.url"))
			if err != nil {
				return errors.New("copy the link command from a paired device or configure fleet.url in the listener directory")
			}
			target = strings.TrimSpace(string(file))
		}
		if target == "" {
			return errors.New("--url is required")
		}
		var p struct{ Code, SignIn string }
		body := map[string]any{"url": target, "name": c.Name}
		if cmd == "link" {
			body["webbuildr"] = true
		}
		if err := call("POST", "listener/pair", body, &p); err != nil {
			return err
		}
		if cmd == "link" {
			fmt.Println("Continue with Webbuildr on your Mac or phone:", p.SignIn)
			fmt.Println("Check the name and code", p.Code, "before approving. This links retained mail for upload and expires in ten minutes.")
		} else {
			fmt.Println("Approve code", p.Code, "on a trusted device within two minutes to sync retained mail.")
		}
		return nil
	case "approve":
		var pending struct {
			Requests []struct{ ID, Code, Name, Role string }
		}
		if err := call("GET", "pair", nil, &pending); err != nil {
			return err
		}
		id := ""
		for _, p := range pending.Requests {
			if code == "" {
				fmt.Printf("%s  %-10s %q\n", p.Code, p.Role, p.Name)
				continue
			}
			if p.Code == code {
				if id != "" {
					return errors.New("ambiguous code, request a new one")
				}
				id = p.ID
				fmt.Printf("Approving %s %q\n", p.Role, p.Name)
			}
		}
		if code == "" {
			return nil
		}
		if id == "" {
			return errors.New("no pending request with that code")
		}
		return call("POST", "pair/"+url.PathEscape(id)+"/approve", struct{}{}, nil)
	case "devices":
		if revoke != "" {
			return call("DELETE", "devices/"+url.PathEscape(revoke), nil, nil)
		}
	}
	var result any
	if err := call("GET", cmd, nil, &result); err != nil {
		return err
	}
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	return enc.Encode(result)
}

func notifications(args []string, out io.Writer) error {
	if len(args) == 0 || (args[0] != "init" && args[0] != "check") {
		return errors.New("use notifications init or notifications check")
	}
	fs := flag.NewFlagSet("notifications "+args[0], flag.ContinueOnError)
	dir := fs.String("data-dir", "", "private relay directory (default ~/.mcatch/relay)")
	var origin, project, env string
	if args[0] == "init" {
		fs.StringVar(&origin, "url", "", "Webbuildr application HTTPS origin")
		fs.StringVar(&project, "project-id", "", "immutable Webbuildr application ID")
		fs.StringVar(&env, "environment", "production", "Webbuildr environment key")
	}
	if err := fs.Parse(args[1:]); err != nil {
		return err
	}
	if fs.NArg() != 0 {
		return errors.New("unexpected positional argument")
	}
	if *dir == "" {
		home, err := os.UserHomeDir()
		if err != nil {
			return err
		}
		*dir = filepath.Join(home, ".mcatch", "relay")
	}
	if args[0] == "init" {
		grant, err := push.Setup(*dir, origin, project, env)
		if err != nil {
			return err
		}
		return json.NewEncoder(out).Encode(grant)
	}
	caps, err := push.Check(context.Background(), *dir)
	if err != nil {
		return err
	}
	return json.NewEncoder(out).Encode(caps)
}
