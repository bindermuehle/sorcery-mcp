//! End-to-end: spawn the binary, speak MCP over stdio, check deck_delta against the fixture.

use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};
use std::process::{Command, Stdio};

const FIXTURES: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/docs/fixtures");

fn fixture(name: &str) -> String {
    std::fs::read_to_string(format!("{FIXTURES}/{name}")).unwrap()
}

#[test]
fn stdio_session_computes_delta() {
    let dir = std::env::temp_dir().join(format!("sorcery-mcp-test-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let db = dir.join("test.db");
    let _ = std::fs::remove_file(&db);

    let mut child = Command::new(env!("CARGO_BIN_EXE_sorcery-mcp"))
        .env("SORCERY_DB", &db)
        // Never write the test data to the iPhone app's copy in iCloud Drive.
        .env("SORCERY_EXPORT", "off")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let mut stdin = child.stdin.take().unwrap();
    let mut stdout = BufReader::new(child.stdout.take().unwrap());
    let mut next_id = 0;
    let mut request = |method: &str, params: Value| -> Value {
        next_id += 1;
        let msg = json!({"jsonrpc": "2.0", "id": next_id, "method": method, "params": params});
        writeln!(stdin, "{msg}").unwrap();
        // A notification in between must not produce output.
        writeln!(stdin, "{}", json!({"jsonrpc": "2.0", "method": "notifications/initialized"})).unwrap();
        stdin.flush().unwrap();
        let mut line = String::new();
        stdout.read_line(&mut line).unwrap();
        let resp: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(resp["id"], next_id, "{resp}");
        resp
    };
    let mut tool = |name: &str, args: Value| -> String {
        let r = request("tools/call", json!({"name": name, "arguments": args}));
        assert_eq!(r["result"]["isError"], false, "{r}");
        r["result"]["content"][0]["text"].as_str().unwrap().to_string()
    };

    tool("list_import", json!({"name": "want", "text": fixture("want.txt"), "kind": "want"}));
    tool("collection_add", json!({"cards": fixture("promised.txt"), "layer": "promised"}));
    let out = tool("deck_delta", json!({"name": "want"}));

    let missing = out.split("Missing:\n").nth(1).unwrap().split("\n\n").next().unwrap();
    assert_eq!(missing.trim(), fixture("expected-delta.txt").trim(), "{out}");

    drop(tool);
    drop(request);
    child.kill().ok();
    child.wait().ok();
    std::fs::remove_dir_all(&dir).ok();
}
