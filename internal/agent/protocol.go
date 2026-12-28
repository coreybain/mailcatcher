package agent

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"slices"
	"strings"
	"time"

	"mailcatcher/internal/update"
)

// The current revision has no handshake. Every request names its version, and
// the same process can still serve clients that open with initialize.
const current = "2026-07-28"

var (
	stdioVersions  = []string{current, "2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"}
	remoteVersions = []string{current, "2025-11-25", "2025-06-18"}
)

const stdioGuidance = fixGuidance + " To test an email yourself, call start_run and point your app at the SMTP settings it returns."

const (
	headerMismatch     = -32020
	unsupportedVersion = -32022
	metaVersion        = "io.modelcontextprotocol/protocolVersion"
	metaCapabilities   = "io.modelcontextprotocol/clientCapabilities"
	metaServer         = "io.modelcontextprotocol/serverInfo"
)

type toolCall struct {
	Name      string          `json:"name"`
	Arguments json.RawMessage `json:"arguments"`
}

func (r request) meta() map[string]json.RawMessage {
	var params struct {
		Meta map[string]json.RawMessage `json:"_meta"`
	}
	json.Unmarshal(r.Params, &params)
	return params.Meta
}

// version is empty for a request from a client that uses initialize.
func (r request) version() (version string) {
	json.Unmarshal(r.meta()[metaVersion], &version)
	return
}

func identity() object { return object{"name": "mcatch", "version": update.Version} }

func finish(id json.RawMessage, result object) object {
	result["resultType"] = "complete"
	result["_meta"] = object{metaServer: identity()}
	return success(id, result)
}

func initialize(req request, versions []string, guidance string) object {
	var params struct{ ProtocolVersion string }
	json.Unmarshal(req.Params, &params)
	// The current revision has no handshake to agree on.
	if version := params.ProtocolVersion; version == current || !slices.Contains(versions, version) {
		params.ProtocolVersion = versions[1]
	}
	return success(req.ID, object{
		"protocolVersion": params.ProtocolVersion,
		"serverInfo":      identity(),
		"capabilities":    object{"tools": object{}},
		"instructions":    guidance,
	})
}

func discover(id json.RawMessage, versions []string, guidance string) object {
	return finish(id, object{
		"supportedVersions": versions, "capabilities": object{"tools": object{}}, "instructions": guidance,
		"ttlMs": 300000, "cacheScope": "private",
	})
}

func listTools(id json.RawMessage, list []tool) object {
	return finish(id, object{"tools": list, "ttlMs": 300000, "cacheScope": "private"})
}

func unsupported(id json.RawMessage, versions []string, requested string) object {
	return object{"jsonrpc": "2.0", "id": id, "error": object{
		"code": unsupportedVersion, "message": "Unsupported protocol version",
		"data": object{"supported": versions, "requested": line(requested, 40)},
	}}
}

// MaxRemoteWait stays under the shortest common proxy timeout.
const MaxRemoteWait = 45 * time.Second

// Hosted clients cap a whole answer at about 150,000 characters.
var remoteLimits = limits{picture: 72 << 10, wait: MaxRemoteWait}

// Remote answers one MCP message sent over HTTP. It serves the fix tools and
// nothing else. A nil reply means the response has no body.
func Remote(ctx context.Context, src FixSource, header http.Header, body []byte) (int, any) {
	var req request
	if !json.Valid(body) {
		return 400, rpcError(nil, -32700, "Parse error")
	}
	if json.Unmarshal(body, &req) != nil || req.JSONRPC != "2.0" || req.Method == "" {
		return 400, rpcError(nil, -32600, "Send one JSON-RPC request per POST")
	}
	if req.ID == nil {
		return 202, nil
	}
	id := req.ID
	if id[0] != '"' && id[0] != '-' && (id[0] < '0' || id[0] > '9') {
		return 400, rpcError(nil, -32600, "Invalid request ID")
	}
	sent, version := header.Get("Mcp-Protocol-Version"), req.version()
	if version == "" && req.Method == "initialize" && sent != current {
		return 200, initialize(req, remoteVersions, fixGuidance)
	}
	if sent == "" {
		return 400, rpcError(id, headerMismatch, "The MCP-Protocol-Version header is required")
	}
	if !slices.Contains(remoteVersions, sent) {
		return 400, unsupported(id, remoteVersions, sent)
	}
	modern := sent == current
	if modern || version != "" {
		if problem := req.mismatch(header, sent, version); problem != "" {
			return 400, rpcError(id, headerMismatch, problem)
		}
	}
	if modern && req.meta()[metaCapabilities] == nil {
		return 400, rpcError(id, -32602, "Client capabilities are required in _meta")
	}
	switch req.Method {
	case "server/discover":
		return 200, discover(id, remoteVersions, fixGuidance)
	case "ping":
		if !modern {
			return 200, success(id, object{})
		}
	case "tools/list":
		return 200, listTools(id, fixTools)
	case "tools/call":
		var call toolCall
		if json.Unmarshal(req.Params, &call) != nil || !isFixTool(call.Name) {
			return 200, rpcError(id, -32602, "Unknown tool")
		}
		return 200, finish(id, callFix(ctx, src, call.Name, call.Arguments, remoteLimits))
	}
	if modern {
		return 404, rpcError(id, -32601, "Method not found")
	}
	return 200, rpcError(id, -32601, "Method not found")
}

// mismatch compares the headers a proxy might act on with the body this server
// acts on. They must agree.
func (r request) mismatch(header http.Header, sent, version string) string {
	if version != sent {
		return "MCP-Protocol-Version does not match the request body"
	}
	if sent != current {
		return ""
	}
	if header.Get("Mcp-Method") != r.Method {
		return "Mcp-Method does not match the request body"
	}
	if r.Method != "tools/call" {
		return ""
	}
	var call toolCall
	json.Unmarshal(r.Params, &call)
	name := header.Get("Mcp-Name")
	if inner, ok := strings.CutPrefix(name, "=?base64?"); ok && strings.HasSuffix(inner, "?=") {
		plain, err := base64.StdEncoding.DecodeString(strings.TrimSuffix(inner, "?="))
		if err != nil {
			return "Mcp-Name is not valid Base64"
		}
		name = string(plain)
	}
	if name == "" || name != call.Name {
		return "Mcp-Name does not match the request body"
	}
	return ""
}
