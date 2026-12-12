//! sorcery-mcp — the MCP server over stdio.
//! stdout carries only MCP messages; logs go to stderr.

use sorcery_mcp::{db, mcp};

fn main() -> anyhow::Result<()> {
    let path = db::default_path();
    let mut db = db::Db::open(&path)?;
    db.export_path = db::default_export_path();
    eprintln!("sorcery-mcp: database at {} ({} cards)", path.display(), db.card_count()?);
    let mut server = mcp::Server::new(db);
    mcp::run(&mut server, std::io::stdin().lock(), std::io::stdout().lock())
}
