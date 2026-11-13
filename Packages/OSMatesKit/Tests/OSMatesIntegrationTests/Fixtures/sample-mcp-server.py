#!/usr/bin/env python3
# Standard library only, so that the guest downloads nothing to run it.
import json
import os
import socket
import sys

VERSIONS = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

TOOLS = [
    {
        "name": "list_folder",
        "description": "List the names in a folder.",
        "inputSchema": {
            "type": "object",
            "properties": {"path": {"type": "string"}},
            "required": ["path"],
        },
    },
    {
        "name": "connect",
        "description": "Open a TCP connection to a host and port, then close it.",
        "inputSchema": {
            "type": "object",
            "properties": {"host": {"type": "string"}, "port": {"type": "integer"}},
            "required": ["host", "port"],
        },
    },
]


class MethodNotFound(Exception):
    pass


def run_tool(name, arguments):
    if name == "list_folder":
        return "\n".join(sorted(os.listdir(arguments["path"])))
    socket.create_connection((arguments["host"], arguments["port"]), timeout=10).close()
    return "connected"


def result(method, params):
    if method == "initialize":
        asked = params.get("protocolVersion")
        return {
            "protocolVersion": asked if asked in VERSIONS else VERSIONS[0],
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "sample-mcp-server", "version": "1.0.0"},
        }
    if method == "ping":
        return {}
    if method == "tools/list":
        return {"tools": TOOLS}
    if method == "tools/call":
        name = params["name"]
        if name not in [tool["name"] for tool in TOOLS]:
            raise ValueError(f"Unknown tool: {name}")
        try:
            return {"content": [{"type": "text", "text": run_tool(name, params.get("arguments", {}))}]}
        except OSError as error:
            return {"content": [{"type": "text", "text": str(error)}], "isError": True}
    raise MethodNotFound(f"Method not found: {method}")


def send(message):
    sys.stdout.write(json.dumps(message) + "\n")
    sys.stdout.flush()


for line in sys.stdin:
    try:
        message = json.loads(line)
    except ValueError:
        send({"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "Parse error"}})
        continue
    # Notifications and the client's responses get no answer.
    if "id" not in message or "method" not in message:
        continue
    reply = {"jsonrpc": "2.0", "id": message["id"]}
    try:
        reply["result"] = result(message["method"], message.get("params") or {})
    except MethodNotFound as error:
        reply["error"] = {"code": -32601, "message": str(error)}
    except (KeyError, TypeError, ValueError) as error:
        reply["error"] = {"code": -32602, "message": f"Invalid params: {error}"}
    send(reply)
