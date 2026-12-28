package agent

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"slices"
	"sync"
	"time"
)

type object = map[string]any

type tool struct {
	Name        string `json:"name"`
	Title       string `json:"title,omitempty"`
	Description string `json:"description"`
	InputSchema object `json:"inputSchema"`
	Annotations object `json:"annotations,omitempty"`
}

func schema(required []string, fields ...string) object {
	properties := object{}
	for _, field := range fields {
		var property any = object{"type": "string", "minLength": 1}
		switch field {
		case "tags", "variants":
			arr := object{"type": "array", "items": object{"type": "string", "minLength": 1}}
			if field == "variants" {
				arr["minItems"], arr["maxItems"], arr["uniqueItems"] = 2, 2, true
			}
			property = arr
		case "links":
			property = object{"type": "integer", "minimum": 0}
		case "timeoutMs":
			property = object{"type": "integer", "minimum": 0, "default": 30000, "description": "Wait in milliseconds. Zero checks existing mail once."}
		case "plainText", "httpsOnly":
			property = object{"type": "boolean"}
		case "design":
			property = object{"type": "boolean", "description": "Count accessibility and privacy findings in failOn too."}
		case "attachment":
			property = object{"type": "string", "minLength": 1, "description": "File name pattern at least one attachment must match, like invoice-*.pdf."}
		case "maxSize":
			property = object{"type": "string", "minLength": 1, "description": "Largest encoded message size, like 60KB."}
		case "failOn":
			property = object{"type": "string", "enum": []string{"warning", "error"}}
		case "checks":
			property = schema([]string{}, "contains", "links", "plainText", "httpsOnly", "attachment", "maxSize")
		}
		properties[field] = property
	}
	return object{"type": "object", "properties": properties, "required": required, "additionalProperties": false}
}

var tools = []tool{
	{Name: "start_run", Description: "Create a private test run before sending mail. Configure the sender with the returned local SMTP settings. Keep this MCP connection open.",
		InputSchema: schema([]string{"project", "name"}, "project", "name")},
	{Name: "list_mail", Description: "List capture IDs and metadata in this run. Filter by exact subject, experiment and all tags.",
		InputSchema: schema([]string{"run"}, "run", "subject", "experiment", "tags")},
	{Name: "wait_for_mail", Description: "Find exactly one capture in this run. Search existing mail first. All tags must match. Use message as the ID for later calls.",
		InputSchema: schema([]string{"run"}, "run", "subject", "experiment", "tags", "timeoutMs")},
	{Name: "check_mail", Description: "Assert literal body content, distinct link count, plain text, absolute HTTPS destinations, an attachment name or a largest size. No links are opened.",
		InputSchema: schema([]string{"run", "id"}, "run", "id", "contains", "links", "plainText", "httpsOnly", "attachment", "maxSize", "failOn", "design")},
	{Name: "inspect_mail", Description: "Show findings, fixes, encoded size and SMTP time. Set failOn to make warnings or errors fail the test.",
		InputSchema: schema([]string{"run", "id"}, "run", "id", "failOn", "design")},
	{Name: "tag_mail", Description: "Replace a capture's tags. Pass an empty array to clear them.",
		InputSchema: schema([]string{"run", "id", "tags"}, "run", "id", "tags")},
	{Name: "compare_mail", Description: "Select two distinct captures by variant tag in A/B order within one experiment. Run identical checks on both.",
		InputSchema: schema([]string{"run", "experiment", "variants"}, "run", "experiment", "variants", "subject", "tags", "checks", "failOn", "design", "timeoutMs")},
	{Name: "end_run", Description: "Stop this run's SMTP listener and discard its credentials.",
		InputSchema: schema([]string{"run"}, "run")},
}

type arguments struct {
	options
	Project   string `json:"project"`
	Name      string `json:"name"`
	Run       string `json:"run"`
	Checks    checks `json:"checks"`
	TimeoutMS *int64 `json:"timeoutMs"`
}

// Enforce tool-specific fields before decoding into the shared Go types.
// In particular, an omitted or null tags field must never clear a message.
func validFields(raw json.RawMessage, spec object) bool {
	var fields map[string]json.RawMessage
	if json.Unmarshal(raw, &fields) != nil || fields == nil {
		return false
	}
	for _, name := range spec["required"].([]string) {
		if fields[name] == nil {
			return false
		}
	}
	for name, value := range fields {
		prop, ok := spec["properties"].(object)[name]
		if !ok || string(value) == "null" || string(value) == `""` {
			return false
		}
		if name == "checks" && !validFields(value, prop.(object)) {
			return false
		}
	}
	return true
}

func parseCall(params json.RawMessage) (string, arguments, bool) {
	var p struct {
		Name      string
		Arguments json.RawMessage
	}
	var a arguments
	if json.Unmarshal(params, &p) != nil {
		return "", a, false
	}
	for _, t := range tools {
		if t.Name != p.Name {
			continue
		}
		if !validFields(p.Arguments, t.InputSchema) || json.Unmarshal(p.Arguments, &a) != nil {
			return "", a, false
		}
		a.timeout = defaultTimeout
		if a.TimeoutMS != nil {
			if *a.TimeoutMS < 0 || *a.TimeoutMS > (1<<63-1)/int64(time.Millisecond) {
				return "", a, false
			}
			a.timeout = time.Duration(*a.TimeoutMS) * time.Millisecond
		}
		if p.Name == "compare_mail" {
			a.checks = a.Checks
		}
		return p.Name, a, true
	}
	return "", a, false
}

type request struct {
	JSONRPC string
	ID      json.RawMessage
	Method  string
	Params  json.RawMessage
}

func success(id json.RawMessage, result any) object {
	return object{"jsonrpc": "2.0", "id": id, "result": result}
}

func rpcError(id json.RawMessage, code int, message string) object {
	return object{"jsonrpc": "2.0", "id": id, "error": object{"code": code, "message": message}}
}

func toolResult(id json.RawMessage, data any, err error) object {
	res, isMail := data.(result)
	if err != nil {
		data = object{"ok": false, "error": err.Error()}
	}
	text, _ := json.Marshal(data)
	return success(id, object{
		"resultType":        "complete",
		"content":           []object{{"type": "text", "text": string(text)}},
		"structuredContent": data, "isError": err != nil || isMail && !res.OK,
	})
}

type session struct {
	listener
	fixes    FixSource
	runs     map[string]run
	pending  map[string]context.CancelFunc
	finished chan object
	workers  sync.WaitGroup
}

// Only the stdio loop owns the run map and writes stdout. Polls run in the
// background so a client can cancel them, send a ping or end another run.
func (s *session) handle(ctx context.Context, line []byte) object {
	var req request
	if !json.Valid(line) {
		return rpcError(nil, -32700, "Parse error")
	}
	if json.Unmarshal(line, &req) != nil || req.JSONRPC != "2.0" || req.Method == "" {
		return rpcError(nil, -32600, "Invalid request")
	}
	if req.ID == nil {
		if req.Method == "notifications/cancelled" {
			var params struct{ RequestID json.RawMessage }
			if json.Unmarshal(req.Params, &params) == nil {
				if cancel := s.pending[string(params.RequestID)]; cancel != nil {
					cancel()
				}
			}
		}
		return nil
	}
	id := req.ID
	if id[0] != '"' && id[0] != '-' && (id[0] < '0' || id[0] > '9') {
		return rpcError(nil, -32600, "Invalid request ID")
	}
	if version := req.version(); version != "" && !slices.Contains(stdioVersions, version) {
		return unsupported(id, stdioVersions, version)
	}
	switch req.Method {
	case "initialize":
		return initialize(req, stdioVersions, stdioGuidance)
	case "server/discover":
		return discover(id, stdioVersions, stdioGuidance)
	case "ping":
		return success(id, object{})
	case "tools/list":
		return listTools(id, slices.Concat(tools, fixTools))
	case "tools/call":
	default:
		return rpcError(id, -32601, "Method not found")
	}
	var call toolCall
	if json.Unmarshal(req.Params, &call) == nil && isFixTool(call.Name) && s.pending[string(id)] == nil {
		return s.background(ctx, id, func(ctx context.Context) object {
			return finish(id, callFix(ctx, s.fixes, call.Name, call.Arguments, localLimits))
		})
	}
	name, a, ok := parseCall(req.Params)
	if !ok || s.pending[string(id)] != nil {
		return rpcError(id, -32602, "Invalid tool name or arguments")
	}
	if name == "start_run" {
		r, smtp, err := s.start(ctx, a.Project, a.Name)
		if err == nil {
			s.runs[r.id] = r
		}
		return toolResult(id, smtp, err)
	}
	r, ok := s.runs[a.Run]
	if !ok {
		return toolResult(id, nil, errors.New("start this run in the current MCP connection"))
	}
	if name == "end_run" {
		err := r.close()
		if err == nil {
			delete(s.runs, r.id)
		}
		return toolResult(id, object{"run": r.id, "ok": err == nil}, err)
	}
	cmd := map[string]string{"check_mail": "check", "inspect_mail": "inspect", "tag_mail": "tag", "list_mail": "list", "compare_mail": "compare", "wait_for_mail": "wait"}[name]
	if (cmd == "wait" || cmd == "compare") && a.timeout > 0 {
		return s.background(ctx, id, func(ctx context.Context) object {
			res, err := r.execute(ctx, cmd, a.options)
			return toolResult(id, res, err)
		})
	}
	res, err := r.execute(ctx, cmd, a.options)
	return toolResult(id, res, err)
}

func (s *session) background(ctx context.Context, id json.RawMessage, work func(context.Context) object) object {
	cancellable, cancel := context.WithCancel(ctx)
	s.pending[string(id)] = cancel
	s.workers.Go(func() {
		select {
		case s.finished <- work(cancellable):
		case <-ctx.Done():
		}
	})
	return nil
}

func (l listener) serveMCP(parent context.Context, in io.Reader, out io.Writer) (err error) {
	ctx, cancel := context.WithCancel(parent)
	s := session{listener: l, fixes: connection{}, runs: map[string]run{}, pending: map[string]context.CancelFunc{}, finished: make(chan object)}
	defer func() {
		cancel()
		s.workers.Wait()
		for _, r := range s.runs {
			if closeErr := r.close(); closeErr != nil && err == nil {
				err = closeErr
			}
		}
	}()

	lines := make(chan []byte)
	scanner := bufio.NewScanner(in)
	scanner.Buffer(nil, 1<<20)
	go func() {
		defer close(lines)
		for scanner.Scan() {
			select {
			case lines <- bytes.Clone(scanner.Bytes()):
			case <-ctx.Done():
				return
			}
		}
	}()
	encoder := json.NewEncoder(out)
	for {
		var reply object
		select {
		case <-ctx.Done():
			return ctx.Err()
		case line, ok := <-lines:
			if !ok {
				return scanner.Err()
			}
			reply = s.handle(ctx, line)
		case reply = <-s.finished:
			key := string(reply["id"].(json.RawMessage))
			s.pending[key]()
			delete(s.pending, key)
		}
		if reply != nil {
			if err := encoder.Encode(reply); err != nil {
				return errors.New("could not write MCP response")
			}
		}
	}
}
