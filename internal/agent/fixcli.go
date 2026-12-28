package agent

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"slices"
	"strings"

	"mailcatcher/internal/store"
)

const fixUsage = `usage: mcatch fix list [--status open|working|fixed|declined|all] [--json]
       mcatch fix show ID [--picture FILE] [--email] [--json]
       mcatch fix working ID
       mcatch fix done ID "what changed"
       mcatch fix decline ID "why"
`

// fixCLI gives agents without the MCP server the same requests, over the same
// connection file.
func fixCLI(ctx context.Context, src FixSource, args []string, out, errOut io.Writer) int {
	usage := func(code int) int {
		fmt.Fprint(errOut, fixUsage)
		return code
	}
	if len(args) == 0 {
		return usage(2)
	}
	cmd, args := args[0], args[1:]
	if cmd == "help" || cmd == "-h" || cmd == "--help" {
		return usage(0)
	}
	fs := flag.NewFlagSet("fix", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	var status, picture string
	var email, asJSON bool
	switch cmd {
	case "list":
		fs.StringVar(&status, "status", "", "")
		fs.BoolVar(&asJSON, "json", false, "")
	case "show":
		fs.StringVar(&picture, "picture", "", "")
		fs.BoolVar(&email, "email", false, "")
		fs.BoolVar(&asJSON, "json", false, "")
	case "working", "done", "decline":
	default:
		return usage(2)
	}
	// Flags can come before or after the ID. A reply can start with a dash.
	var words []string
	if (cmd == "done" || cmd == "decline") && len(args) == 2 {
		words, args = args, nil
	}
	for len(args) > 0 {
		if err := fs.Parse(args); err != nil {
			if errors.Is(err, flag.ErrHelp) {
				return usage(0)
			}
			return usage(2)
		}
		if args = fs.Args(); len(args) > 0 {
			words, args = append(words, args[0]), args[1:]
		}
	}
	want := map[string]int{"list": 0, "show": 1, "working": 1, "done": 2, "decline": 2}[cmd]
	if len(words) != want || status != "" && status != "all" && !slices.Contains(statuses, status) {
		return usage(2)
	}
	if err := runFix(ctx, src, cmd, words, status, picture, email, asJSON, out); err != nil {
		if asJSON {
			json.NewEncoder(out).Encode(object{"ok": false, "error": err.Error()})
		} else {
			fmt.Fprintln(errOut, err)
		}
		return 1
	}
	return 0
}

func runFix(ctx context.Context, src FixSource, cmd string, words []string, status, picture string, email, asJSON bool, out io.Writer) error {
	switch cmd {
	case "list":
		list, err := src.Fixes(ctx, strings.TrimSuffix(status, "all"), 0)
		if err != nil {
			return err
		}
		if status == "" {
			list = slices.DeleteFunc(list, func(f store.Fix) bool { return f.Status == "fixed" || f.Status == "declined" })
		}
		if asJSON {
			return json.NewEncoder(out).Encode(object{"fixes": list})
		}
		fmt.Fprintln(out, strings.TrimSpace(describeList(list)))
		return nil
	case "working", "done", "decline":
		reply := ""
		if len(words) > 1 {
			reply = words[1]
		}
		fix, err := updateFix(ctx, src, words[0], map[string]string{"working": "working", "done": "fixed", "decline": "declined"}[cmd], reply)
		if err == nil {
			fmt.Fprintf(out, "Fix request %s is now %s.\n", fix.ID, fix.Status)
		}
		return err
	}

	fix, err := src.Fix(ctx, words[0])
	if err != nil {
		return err
	}
	var body *FixEmail
	if email {
		m, err := src.FixEmail(ctx, words[0])
		if err != nil {
			return err
		}
		body = &m
	}
	if picture != "" {
		if len(fix.Picture) == 0 {
			return errors.New("this fix request has no picture")
		}
		if err := saveNew(picture, fix.Picture); err != nil {
			return err
		}
	}
	if asJSON {
		fix.Picture = nil // Pictures go to a file.
		return json.NewEncoder(out).Encode(struct {
			store.Fix
			Body *FixEmail `json:"body,omitempty"`
		}{fix, body})
	}
	fmt.Fprint(out, Describe(fix))
	if picture != "" {
		fmt.Fprintln(out, "\nSaved the picture.")
	}
	if body == nil {
		return nil
	}
	for _, part := range []struct{ name, content string }{{"html", body.HTML}, {"text", body.Text}} {
		if part.content == "" {
			continue
		}
		page, err := describeEmail(*body, part.name, 0, len(part.content))
		if err != nil {
			return err
		}
		fmt.Fprint(out, "\n", page)
	}
	return nil
}

func saveNew(path string, data []byte) error {
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if errors.Is(err, os.ErrExist) {
		return errors.New("that picture file already exists. Choose another name")
	}
	if err != nil {
		return errors.New("could not create the picture file")
	}
	_, err = file.Write(data)
	if closeErr := file.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		os.Remove(path)
		return errors.New("could not write the picture file")
	}
	return nil
}
