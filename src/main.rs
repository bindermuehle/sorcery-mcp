//! sorcery-mcp — local Sorcery: Contested Realm collection manager, exposed only as an MCP server over stdio.
//! stdout carries only MCP messages; logs go to stderr.

mod db;
mod mcp;
mod parse;
mod text;
mod tools;

use std::path::PathBuf;

fn db_path() -> PathBuf {
    if let Some(p) = std::env::var_os("SORCERY_DB") {
        return PathBuf::from(p);
    }
    dirs::data_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join("sorcery-mcp")
        .join("sorcery.db")
}

fn main() -> anyhow::Result<()> {
    let path = db_path();
    let db = db::Db::open(&path)?;
    eprintln!("sorcery-mcp: database at {} ({} cards)", path.display(), db.card_count()?);
    let mut server = mcp::Server::new(db);
    mcp::run(&mut server, std::io::stdin().lock(), std::io::stdout().lock())
}
