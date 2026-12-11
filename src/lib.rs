//! sorcery-mcp: local Sorcery: Contested Realm collection manager.
//! Two programs share this library: the MCP server (`sorcery-mcp`) and the terminal entry app
//! (`sorcery-entry`). Both use the same SQLite database.

pub mod db;
pub mod mcp;
pub mod parse;
pub mod search;
pub mod text;
pub mod tools;
