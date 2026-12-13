//! Minimal MCP server: newline-delimited JSON-RPC 2.0 over stdio.

use crate::db::Db;
use crate::tools;
use anyhow::Result;
use serde_json::{json, Value};
use std::io::{BufRead, Write};

const DEFAULT_PROTOCOL: &str = "2025-06-18";

const INSTRUCTIONS: &str = "Collection manager for Sorcery: Contested Realm. \
The collection is split into layers: 'owned' (physical copies), 'ordered' (bought, not arrived), \
'promised' (promised by someone), or any other name. Lists (decks, want lists, ...) are separate from the collection; \
a deck's 'collection' section is Sorcery's in-game Collection zone, not the card collection. \
Card inputs are paste lists: one 'N Name' per line, optional '# Section' headers. \
Unknown card names are never stored: ask the user which card was meant. \
The iPhone app (Sorcery Check) can send scanned cards; they are imported automatically every 20 seconds, import_phone_scans does it at once.";

pub struct Server {
    db: Db,
}

impl Server {
    pub fn new(db: Db) -> Self {
        Server { db }
    }

    /// Handles one line of input; returns the line to write back, if any.
    pub fn handle_line(&mut self, line: &str) -> Option<String> {
        let msg: Value = match serde_json::from_str(line) {
            Ok(v) => v,
            Err(e) => return Some(error(Value::Null, -32700, &format!("parse error: {e}")).to_string()),
        };
        if let Value::Array(items) = &msg {
            let out: Vec<Value> = items.iter().filter_map(|m| self.handle(m)).collect();
            return (!out.is_empty()).then(|| Value::Array(out).to_string());
        }
        self.handle(&msg).map(|v| v.to_string())
    }

    pub fn handle(&mut self, msg: &Value) -> Option<Value> {
        let Some(obj) = msg.as_object() else {
            return Some(error(Value::Null, -32600, "invalid request"));
        };
        // Notifications have no id; messages without a method are responses. Neither gets a reply.
        let id = obj.get("id")?.clone();
        let method = obj.get("method")?.as_str().unwrap_or("");
        let params = obj.get("params").cloned().unwrap_or_else(|| json!({}));

        let result = match method {
            "initialize" => {
                let version = params
                    .get("protocolVersion")
                    .and_then(|v| v.as_str())
                    .unwrap_or(DEFAULT_PROTOCOL);
                Ok(json!({
                    "protocolVersion": version,
                    "capabilities": { "tools": {} },
                    "serverInfo": { "name": "sorcery-mcp", "version": env!("CARGO_PKG_VERSION") },
                    "instructions": INSTRUCTIONS,
                }))
            }
            "ping" => Ok(json!({})),
            "tools/list" => Ok(json!({ "tools": tools::definitions() })),
            "tools/call" => self.tools_call(&params),
            other => Err((-32601, format!("method not found: {other}"))),
        };
        Some(match result {
            Ok(r) => json!({ "jsonrpc": "2.0", "id": id, "result": r }),
            Err((code, m)) => error(id, code, &m),
        })
    }

    fn tools_call(&mut self, params: &Value) -> Result<Value, (i64, String)> {
        let name = params
            .get("name")
            .and_then(|v| v.as_str())
            .ok_or((-32602, "tools/call needs a 'name'".to_string()))?;
        let empty = json!({});
        let args = params.get("arguments").filter(|a| !a.is_null()).unwrap_or(&empty);
        let (text, is_error) = match tools::call(&mut self.db, name, args) {
            Ok(t) => (t, false),
            Err(e) => {
                eprintln!("sorcery-mcp: {name} failed: {e:#}");
                (format!("Error: {e:#}"), true)
            }
        };
        Ok(json!({ "content": [{ "type": "text", "text": text }], "isError": is_error }))
    }
}

fn error(id: Value, code: i64, message: &str) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "error": { "code": code, "message": message } })
}

pub fn run<R: BufRead, W: Write>(server: &mut Server, input: R, mut output: W) -> Result<()> {
    for line in input.lines() {
        let line = line?;
        if line.trim().is_empty() {
            continue;
        }
        if let Some(resp) = server.handle_line(&line) {
            writeln!(output, "{resp}")?;
            output.flush()?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn server() -> Server {
        Server::new(Db::memory().unwrap())
    }

    fn call(s: &mut Server, msg: Value) -> Value {
        s.handle(&msg).expect("expected a response")
    }

    #[test]
    fn initialize_echoes_protocol_version() {
        let mut s = server();
        let r = call(&mut s, json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}));
        assert_eq!(r["result"]["protocolVersion"], "2024-11-05");
        assert_eq!(r["result"]["serverInfo"]["name"], "sorcery-mcp");
        assert!(r["result"]["capabilities"]["tools"].is_object());
    }

    #[test]
    fn notifications_get_no_response() {
        let mut s = server();
        assert!(s.handle(&json!({"jsonrpc":"2.0","method":"notifications/initialized"})).is_none());
        assert!(s.handle(&json!({"jsonrpc":"2.0","method":"tools/list"})).is_none());
    }

    #[test]
    fn ping_unknown_method_and_parse_error() {
        let mut s = server();
        assert_eq!(call(&mut s, json!({"jsonrpc":"2.0","id":"a","method":"ping"}))["result"], json!({}));
        let r = call(&mut s, json!({"jsonrpc":"2.0","id":2,"method":"resources/list"}));
        assert_eq!(r["error"]["code"], -32601);
        assert_eq!(r["id"], 2);
        let r: Value = serde_json::from_str(&s.handle_line("{not json").unwrap()).unwrap();
        assert_eq!(r["error"]["code"], -32700);
    }

    #[test]
    fn tools_list_has_schemas() {
        let mut s = server();
        let r = call(&mut s, json!({"jsonrpc":"2.0","id":1,"method":"tools/list"}));
        let tools = r["result"]["tools"].as_array().unwrap();
        assert_eq!(tools.len(), 20);
        for t in tools {
            assert!(t["name"].is_string() && t["description"].is_string());
            assert_eq!(t["inputSchema"]["type"], "object");
        }
    }

    #[test]
    fn tool_failure_is_error_result() {
        let mut s = server();
        let r = call(&mut s, json!({"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_show","arguments":{"name":"nope"}}}));
        assert_eq!(r["result"]["isError"], true);
        let r = call(&mut s, json!({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"no_such_tool"}}));
        assert_eq!(r["result"]["isError"], true);
    }
}
