//! sorcery-mcp — the MCP server over stdio.
//! stdout carries only MCP messages; logs go to stderr.

use sorcery_mcp::{db, mcp, tools};

fn main() -> anyhow::Result<()> {
    let path = db::default_path();
    let mut db = db::Db::open(&path)?;
    db.export_path = db::default_export_path();
    eprintln!("sorcery-mcp: database at {} ({} cards)", path.display(), db.card_count()?);
    // Cards sent from the iPhone app arrive without a tool call.
    tools::watch_inbox(path.clone(), db.export_path.clone());
    let mut server = mcp::Server::new(db);
    mcp::run(&mut server, std::io::stdin().lock(), std::io::stdout().lock())
}
