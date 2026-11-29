//! Drives the katalog-mcp binary over pipes against a throwaway library.

use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};
use std::path::Path;
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};

struct Server {
    child: Child,
    stdin: Option<ChildStdin>,
    stdout: BufReader<ChildStdout>,
    next: i64,
}

impl Server {
    /// `db` is the library file; HOME points elsewhere so nothing real is touched.
    fn start(db: &Path, home: &Path) -> Server {
        let mut child = Command::new(env!("CARGO_BIN_EXE_katalog-mcp"))
            .env("KATALOG_DB", db)
            .env("HOME", home)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        Server {
            stdin: child.stdin.take(),
            stdout: BufReader::new(child.stdout.take().unwrap()),
            child,
            next: 1,
        }
    }

    fn send_raw(&mut self, line: &str) {
        let stdin = self.stdin.as_mut().unwrap();
        writeln!(stdin, "{line}").unwrap();
        stdin.flush().unwrap();
    }

    fn read(&mut self) -> Value {
        let mut line = String::new();
        self.stdout.read_line(&mut line).unwrap();
        assert!(!line.is_empty(), "server closed stdout");
        serde_json::from_str(&line).unwrap()
    }

    fn rpc(&mut self, method: &str, params: Value) -> Value {
        let id = self.next;
        self.next += 1;
        self.send_raw(&json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}).to_string());
        let reply = self.read();
        assert_eq!(reply["id"], id);
        reply
    }

    /// Returns (isError, parsed JSON text or raw message).
    fn call(&mut self, tool: &str, args: Value) -> (bool, Value) {
        let r = self.rpc("tools/call", json!({"name": tool, "arguments": args}));
        let text = r["result"]["content"][0]["text"].as_str().unwrap().to_string();
        let is_error = r["result"]["isError"].as_bool().unwrap();
        (is_error, serde_json::from_str(&text).unwrap_or(Value::String(text)))
    }
}

fn setup() -> (tempfile::TempDir, std::path::PathBuf, i64) {
    let tmp = tempfile::tempdir().unwrap();
    let db = tmp.path().join("lib/library.db");
    let books = tmp.path().join("books");
    let lib = katalog::Library::open(db.to_string_lossy().into(), books.to_string_lossy().into()).unwrap();
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/sample.epub");
    let id = lib.import(fixture.to_string_lossy().into(), true, true).unwrap().id;
    (tmp, db, id)
}

#[test]
fn protocol_basics() {
    let (tmp, db, _) = setup();
    let home = tmp.path().join("home");
    let mut s = Server::start(&db, &home);

    let r = s.rpc("initialize", json!({"protocolVersion": "2025-03-26"}));
    assert_eq!(r["result"]["protocolVersion"], "2025-03-26");
    assert_eq!(r["result"]["serverInfo"]["name"], "katalog");
    let r = s.rpc("initialize", json!({"protocolVersion": "1999-01-01"}));
    assert_eq!(r["result"]["protocolVersion"], "2025-11-25");

    // A notification gets no reply: the next line read is the ping's.
    s.send_raw(r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#);
    assert_eq!(s.rpc("ping", json!({}))["result"], json!({}));

    // String ids echo verbatim; blank lines are ignored.
    s.send_raw("");
    s.send_raw(r#"{"jsonrpc":"2.0","id":"abc","method":"ping"}"#);
    assert_eq!(s.read()["id"], "abc");

    let tools = s.rpc("tools/list", json!({}))["result"]["tools"].clone();
    let names: Vec<_> = tools.as_array().unwrap().iter().map(|t| t["name"].as_str().unwrap()).collect();
    assert_eq!(names, ["search_books", "get_book", "update_book"]);
    for t in tools.as_array().unwrap() {
        assert_eq!(t["inputSchema"]["type"], "object");
        assert_eq!(t["inputSchema"]["additionalProperties"], false);
    }
    assert_eq!(tools[0]["annotations"]["readOnlyHint"], true);
    assert_eq!(tools[2]["annotations"], Value::Null);

    assert_eq!(s.rpc("tools/call", json!({"name": "nope"}))["error"]["code"], -32602);
    assert_eq!(s.rpc("no/such", json!({}))["error"]["code"], -32601);

    s.send_raw("not json");
    let r = s.read();
    assert_eq!(r["error"]["code"], -32700);
    assert_eq!(r["id"], Value::Null);
    s.send_raw("[]");
    assert_eq!(s.read()["error"]["code"], -32600);

    // Exits cleanly when stdin closes.
    drop(s.stdin.take());
    assert!(s.child.wait().unwrap().success());
}

#[test]
fn search_get_update() {
    let (tmp, db, id) = setup();
    let mut s = Server::start(&db, &tmp.path().join("home"));

    let (err, r) = s.call("search_books", json!({"query": "zen  LOVELACE"}));
    assert!(!err);
    assert_eq!(r["total"], 1);
    assert_eq!(r["books"][0]["id"], id);
    let (_, r) = s.call("search_books", json!({"query": "zen nonexistent"}));
    assert_eq!(r["total"], 0);
    let (_, r) = s.call("search_books", json!({}));
    assert_eq!(r["total"], 1);
    assert!(s.call("search_books", json!({"limit": 0})).0);

    let (err, book) = s.call("get_book", json!({"id": id}));
    assert!(!err);
    assert_eq!(book["title"], "The Zen of Katalog");
    assert!(s.call("get_book", json!({"id": 9999})).0);

    let (err, b) = s.call("update_book", json!({"id": id, "title": " New Title ", "series": ""}));
    assert!(!err, "{b}");
    assert_eq!(b["title"], "New Title");
    assert_eq!(b["series"], Value::Null);
    let (_, again) = s.call("get_book", json!({"id": id}));
    assert_eq!(again["title"], "New Title");
    assert_eq!(again["authors"], book["authors"]);

    // The EPUB itself carries the edit.
    let lib = katalog::Library::open_existing(db.to_str().unwrap()).unwrap();
    let path = lib.get(id).unwrap().unwrap().file_path;
    assert_eq!(katalog::epub::parse(Path::new(&path)).unwrap().title, "New Title");

    for bad in [
        json!({"id": id, "title": ""}),
        json!({"id": id, "title": null}),
        json!({"id": id, "language": null}),
        json!({"id": id, "authors": []}),
        json!({"id": id, "authors": [" "]}),
        json!({"id": id, "series_index": 100001}),
        json!({"id": id, "series_index": "2"}),
        json!({"id": id, "bogus": 1}),
        json!({"title": "x"}),
        json!({"id": 1.5}),
    ] {
        assert!(s.call("update_book", bad.clone()).0, "should reject {bad}");
    }
    let (_, still) = s.call("get_book", json!({"id": id}));
    assert_eq!(still["title"], "New Title");

    // Paths carry the username; they must never reach the model.
    let (_, all) = s.call("search_books", json!({}));
    for v in [&all, &book, &again] {
        let text = v.to_string();
        assert!(!text.contains("file_path") && !text.contains("cover_path"));
        assert!(!text.contains(tmp.path().to_str().unwrap()));
    }
}

#[test]
fn missing_library_is_a_tool_error() {
    let tmp = tempfile::tempdir().unwrap();
    let mut s = Server::start(&tmp.path().join("nope/library.db"), tmp.path());
    let (err, msg) = s.call("search_books", json!({}));
    assert!(err);
    assert!(msg.as_str().unwrap().contains("Katalog library not found"));
    assert!(!tmp.path().join("nope").exists());
}
