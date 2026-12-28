package agent

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
)

// Main takes the arguments after mcatch, including the subcommand.
func Main(args []string) int {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	return cli(ctx, args, os.Stdin, os.Stdout, os.Stderr)
}

func cli(ctx context.Context, args []string, in io.Reader, out, errOut io.Writer) int {
	if len(args) == 0 {
		fmt.Fprintln(errOut, "usage: mcatch run|list|wait|check|inspect|compare|tag|fix|mcp|agent-access")
		return 2
	}

	cmd, args := args[0], args[1:]
	switch cmd {
	case "fix":
		return fixCLI(ctx, connection{}, args, out, errOut)
	case "agent-access":
		return agentAccess(args, out, errOut)
	}
	fs := flag.NewFlagSet(cmd, flag.ContinueOnError)
	fs.SetOutput(io.Discard) // The flag package echoes invalid values.
	var o options
	var project, name, requested string
	var asJSON, clear bool
	needsID := cmd == "tag" || cmd == "check" || cmd == "inspect"
	usage := "mcatch " + cmd
	switch cmd {
	case "run":
		usage += " --project PROJECT --name NAME -- COMMAND [ARG ...]"
		fs.StringVar(&project, "project", "", "Project for this test")
		fs.StringVar(&name, "name", "", "Test name")
	case "mcp":
	case "wait", "list", "compare", "check", "inspect", "tag":
		if needsID {
			usage += " ID"
			if len(args) > 0 && !strings.HasPrefix(args[0], "-") {
				o.ID, args = args[0], args[1:]
			}
		}
		usage += " [flags]"
		fs.BoolVar(&asJSON, "json", false, "Write one JSON result")
		fs.StringVar(&requested, "run", "", "Require this run ID to match MCATCH_RUN_ID")
	default:
		fmt.Fprintln(errOut, "unknown agent command")
		return 2
	}
	if cmd == "wait" || cmd == "list" || cmd == "compare" {
		fs.StringVar(&o.Subject, "subject", "", "Exact subject")
		fs.StringVar(&o.Experiment, "experiment", "", "Experiment name")
	}
	if cmd == "wait" || cmd == "list" || cmd == "compare" || cmd == "tag" {
		fs.Func("tag", "Tag to require or set, repeat for several", func(tag string) error {
			o.Tags = append(o.Tags, tag)
			return nil
		})
	}
	if cmd == "tag" {
		fs.BoolVar(&clear, "clear", false, "Remove all tags")
	}
	if cmd == "wait" || cmd == "compare" {
		fs.DurationVar(&o.timeout, "timeout", defaultTimeout, "Time to wait for mail, 0 for one query")
	}
	if cmd == "compare" {
		fs.Func("variant", "Variant tag, specify twice in A/B order", func(tag string) error {
			o.Variants = append(o.Variants, tag)
			return nil
		})
	}
	if cmd == "check" || cmd == "compare" {
		fs.StringVar(&o.Contains, "contains", "", "Literal text to find in a message body")
		fs.Func("links", "Expected distinct link count", func(s string) error {
			n, err := strconv.Atoi(s)
			o.Links = &n
			return err
		})
		fs.BoolVar(&o.PlainText, "require-text", false, "Require a nonempty plain-text part")
		fs.BoolVar(&o.HTTPSOnly, "https-only", false, "Require all links to be absolute HTTPS URLs")
		fs.StringVar(&o.Attachment, "attachment", "", "Require an attachment whose name matches this pattern, like invoice-*.pdf")
		fs.StringVar(&o.MaxSize, "max-size", "", "Largest encoded message size, like 60KB")
	}
	if cmd == "check" || cmd == "compare" || cmd == "inspect" {
		fs.StringVar(&o.FailOn, "fail-on", "", "Fail on inspection findings at warning or error level")
		fs.BoolVar(&o.Design, "design", false, "Count accessibility and privacy findings too")
	}

	parseErr := fs.Parse(args)
	if needsID && o.ID == "" && fs.NArg() == 1 {
		o.ID = fs.Arg(0)
	} else if cmd != "run" && fs.NArg() != 0 {
		parseErr = errors.New("unexpected arguments")
	}
	// An explicit empty filter should never silently select more messages.
	fs.Visit(func(f *flag.Flag) {
		switch f.Name {
		case "subject", "experiment", "contains", "run", "fail-on", "attachment", "max-size":
			if parseErr == nil && f.Value.String() == "" {
				parseErr = errors.New("empty argument")
			}
		}
	})
	if parseErr == nil {
		parseErr = o.checks.validate()
	}
	missingCommand := cmd == "run" && fs.NArg() == 0
	invalidTags := cmd == "tag" && clear == (len(o.Tags) > 0)
	if parseErr != nil || missingCommand || invalidTags || needsID && o.ID == "" {
		fmt.Fprintln(errOut, "usage:", usage)
		fs.SetOutput(errOut)
		fs.PrintDefaults()
		if errors.Is(parseErr, flag.ErrHelp) {
			return 0
		}
		return 2
	}

	fail := func(err error) int {
		if asJSON {
			json.NewEncoder(out).Encode(map[string]any{"ok": false, "error": err.Error()})
		} else {
			fmt.Fprintln(errOut, err)
		}
		return 1
	}
	l, err := newListener(os.Getenv("MCATCH_URL"))
	if err != nil {
		return fail(err)
	}
	switch cmd {
	case "mcp":
		if err := l.serveMCP(ctx, in, out); err != nil {
			return fail(err)
		}
		return 0
	case "run":
		return l.child(ctx, project, name, fs.Args(), in, out, errOut)
	}
	r, err := l.bind(os.Getenv("MCATCH_RUN_ID"), os.Getenv("MCATCH_RUN_TOKEN"))
	if err != nil {
		return fail(err)
	}
	if requested != "" && requested != r.id {
		return fail(errors.New("requested run does not match MCATCH_RUN_ID"))
	}
	res, err := r.execute(ctx, cmd, o)
	if err != nil {
		return fail(err)
	}
	if asJSON {
		if json.NewEncoder(out).Encode(res) != nil {
			return 1
		}
	} else {
		res.print(out)
	}
	if !res.OK {
		return 1
	}
	return 0
}

func (l listener) child(ctx context.Context, project, name string, args []string, in io.Reader, out, errOut io.Writer) (code int) {
	r, smtp, err := l.start(ctx, project, name)
	if err != nil {
		fmt.Fprintln(errOut, err)
		return 1
	}
	defer func() {
		if err := r.close(); err != nil {
			fmt.Fprintln(errOut, "could not close private run:", err)
			if code == 0 {
				code = 1
			}
		}
	}()
	cmd := exec.CommandContext(ctx, args[0], args[1:]...)
	cmd.Stdin, cmd.Stdout, cmd.Stderr = in, out, errOut
	cmd.Env = append(os.Environ(),
		"SMTP_HOST="+smtp.SMTPHost, "SMTP_PORT="+strconv.Itoa(smtp.SMTPPort), "SMTP_URL="+smtp.SMTPURL,
		"MCATCH_RUN_ID="+r.id, "MCATCH_RUN_TOKEN="+r.token)
	if err := cmd.Run(); err != nil {
		var exit *exec.ExitError
		if errors.As(err, &exit) && exit.ExitCode() >= 0 {
			return exit.ExitCode()
		}
		fmt.Fprintln(errOut, "test command could not start or was interrupted")
		return 1
	}
	return 0
}

func (res result) print(w io.Writer) {
	fmt.Fprintln(w, "Run", res.Run)
	if res.Messages != nil {
		fmt.Fprintln(w, len(*res.Messages), "matching messages")
		for _, m := range *res.Messages {
			m.print(w)
		}
		if res.Limited {
			fmt.Fprintln(w, "Results may be incomplete at the 500-message limit.")
		}
	}
	if res.report != nil {
		res.report.print(w)
	}
	for _, rep := range res.Variants {
		fmt.Fprintf(w, "Variant %q  ", rep.Variant)
		rep.print(w)
	}
}

func (m summary) print(w io.Writer) {
	fmt.Fprintf(w, "%s  %.1f KB  SMTP %d ms", m.Message, float64(m.Size)/1000, m.SMTPMillis)
	if m.Experiment != "" {
		fmt.Fprintf(w, "  experiment %q", m.Experiment)
	}
	if len(m.Tags) != 0 {
		fmt.Fprintf(w, "  tags %q", m.Tags)
	}
	fmt.Fprintln(w)
}

func (rep report) print(w io.Writer) {
	rep.summary.print(w)
	if rep.Assertions > 0 {
		fmt.Fprintf(w, "  %d/%d assertions passed\n", rep.Assertions-len(rep.Failed), rep.Assertions)
		for _, name := range rep.Failed {
			fmt.Fprintln(w, "  failed", name)
		}
	}
	if in := rep.Inspection; in != nil {
		if !in.Available {
			fmt.Fprintln(w, "  Inspection unavailable")
		}
		text := "missing"
		if in.PlainText {
			text = "present"
		}
		fmt.Fprintf(w, "  Plain text %s, %d distinct links", text, in.Links)
		if !in.LinksComplete {
			fmt.Fprint(w, " (incomplete)")
		}
		fmt.Fprintln(w)
		fmt.Fprintf(w, "  %d passed, %d warnings, %d errors, %d unchecked\n", in.Passed, in.Warnings, in.Errors, in.Unchecked)
		if in.Uncounted > 0 {
			fmt.Fprintf(w, "  %d accessibility, privacy or staging link findings not counted, add --design to include them\n", in.Uncounted)
		}
		for _, f := range in.Findings {
			if f.Severity != "passed" {
				fmt.Fprintf(w, "  %s %s (%s)  %s %s\n", f.Severity, f.Rule, f.Location, f.Message, f.Fix)
			}
		}
	}
}
