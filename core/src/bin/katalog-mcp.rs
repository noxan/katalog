//! Local stdio MCP server: lets an AI assistant search and edit the Katalog
//! library. Newline-delimited JSON-RPC 2.0; stdout carries protocol only.

use std::io::{BufRead, Write};
use std::panic::{catch_unwind, AssertUnwindSafe};

use katalog::library::BookPatch;
use katalog::{matching, Book, Library};
use serde_json::{json, Map, Value};

const VERSIONS: [&str; 4] = ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"];
const NOTIFY_NAME: &str = "org.stromer.katalog.library-changed";

fn main() {
    #[cfg(target_os = "macos")]
    disclaim();

    let stdin = std::io::stdin();
    let mut stdin = stdin.lock();
    let mut out = std::io::stdout().lock();
    let mut buf = Vec::new();
    loop {
        buf.clear();
        match stdin.read_until(b'\n', &mut buf) {
            Ok(0) | Err(_) => break,
            Ok(_) => {}
        }
        let line = String::from_utf8_lossy(&buf);
        if line.trim().is_empty() {
            continue;
        }
        if let Some(reply) = handle(line.trim()) {
            let _ = writeln!(out, "{reply}");
            let _ = out.flush();
        }
    }
}

/// Re-exec with this binary as its own macOS "responsible process". The
/// sandboxed app's container only admits processes whose responsible process is
/// signed by the same team; launched by Claude Desktop that would be Claude.
#[cfg(target_os = "macos")]
fn disclaim() {
    use std::ffi::{c_char, c_int, c_void, CString};
    use std::os::unix::ffi::OsStrExt;

    // An explicit KATALOG_DB means a custom library outside the container.
    if std::env::var_os("KATALOG_DB").is_some() || std::env::var_os("__KATALOG_MCP_DISCLAIMED").is_some() {
        return;
    }
    extern "C" {
        fn dlsym(handle: *mut c_void, name: *const c_char) -> *mut c_void;
        fn posix_spawnattr_init(attr: *mut *mut c_void) -> c_int;
        fn posix_spawnattr_setflags(attr: *mut *mut c_void, flags: i16) -> c_int;
        fn posix_spawn(
            pid: *mut c_int,
            path: *const c_char,
            file_actions: *const c_void,
            attr: *const *mut c_void,
            argv: *const *mut c_char,
            envp: *const *mut c_char,
        ) -> c_int;
        static environ: *const *mut c_char;
    }
    const RTLD_DEFAULT: *mut c_void = -2isize as *mut c_void;
    const POSIX_SPAWN_SETEXEC: i16 = 0x40;

    // Private symbol: resolve at runtime so a missing one just skips this.
    let sym = unsafe { dlsym(RTLD_DEFAULT, c"responsibility_spawnattrs_setdisclaim".as_ptr()) };
    if sym.is_null() {
        return;
    }
    let setdisclaim: unsafe extern "C" fn(*mut *mut c_void, c_int) -> c_int = unsafe { std::mem::transmute(sym) };
    let Ok(exe) = std::env::current_exe() else { return };
    let mut args = vec![exe.as_os_str().as_bytes().to_vec()];
    args.extend(std::env::args_os().skip(1).map(|a| a.as_bytes().to_vec()));
    let Ok(args) = args.into_iter().map(CString::new).collect::<Result<Vec<_>, _>>() else { return };
    let mut argv: Vec<*mut c_char> = args.iter().map(|a| a.as_ptr() as *mut c_char).collect();
    argv.push(std::ptr::null_mut());
    std::env::set_var("__KATALOG_MCP_DISCLAIMED", "1");
    unsafe {
        let mut attr: *mut c_void = std::ptr::null_mut();
        if posix_spawnattr_init(&mut attr) != 0
            || posix_spawnattr_setflags(&mut attr, POSIX_SPAWN_SETEXEC) != 0
            || setdisclaim(&mut attr, 1) != 0
        {
            return;
        }
        let mut pid = 0;
        // Replaces this process (same pid, stdio inherited); only returns on failure.
        posix_spawn(&mut pid, argv[0], std::ptr::null(), &attr, argv.as_ptr(), environ);
    }
}

/// Tell the running app to reload (it observes this Darwin notification).
fn notify_app() {
    #[cfg(target_os = "macos")]
    {
        extern "C" {
            fn notify_post(name: *const std::ffi::c_char) -> u32;
        }
        let name = std::ffi::CString::new(NOTIFY_NAME).unwrap();
        unsafe { notify_post(name.as_ptr()) };
    }
}

fn error(id: Value, code: i32, message: &str) -> Value {
    json!({"jsonrpc": "2.0", "id": id, "error": {"code": code, "message": message}})
}

/// One request line to at most one reply line (notifications get none).
fn handle(line: &str) -> Option<Value> {
    let msg: Value = match serde_json::from_str(line) {
        Ok(v) => v,
        Err(_) => return Some(error(Value::Null, -32700, "Parse error")),
    };
    let Some(req) = msg.as_object() else {
        return Some(error(Value::Null, -32600, "Invalid request"));
    };
    let id = req.get("id")?.clone();
    let Some(method) = req.get("method").and_then(Value::as_str) else {
        return Some(error(id, -32600, "Invalid request"));
    };
    let params = req.get("params").cloned().unwrap_or(Value::Null);
    let result = match method {
        "initialize" => {
            let asked = params.get("protocolVersion").and_then(Value::as_str).unwrap_or_default();
            let version = VERSIONS.iter().find(|v| **v == asked).unwrap_or(&VERSIONS[3]);
            json!({
                "protocolVersion": version,
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "katalog", "version": env!("CARGO_PKG_VERSION")},
            })
        }
        "ping" => json!({}),
        "tools/list" => json!({"tools": tool_list()}),
        "tools/call" => {
            let Some(name) = params.get("name").and_then(Value::as_str) else {
                return Some(error(id, -32602, "Missing tool name"));
            };
            if !["search_books", "get_book", "update_book"].contains(&name) {
                return Some(error(id, -32602, &format!("Unknown tool: {name}")));
            }
            let args = params.get("arguments").cloned().unwrap_or(Value::Null);
            let outcome = catch_unwind(AssertUnwindSafe(|| call_tool(name, &args)))
                .unwrap_or_else(|_| Err("Internal error while reading the book file.".into()));
            match outcome {
                Ok(v) => json!({"content": [{"type": "text", "text": v.to_string()}], "isError": false}),
                Err(m) => json!({"content": [{"type": "text", "text": m}], "isError": true}),
            }
        }
        _ => return Some(error(id, -32601, &format!("Method not found: {method}"))),
    };
    Some(json!({"jsonrpc": "2.0", "id": id, "result": result}))
}

fn tool_list() -> Value {
    json!([
        {
            "name": "search_books",
            "description": "Search the Katalog ebook library. Every word of the query must match the title, an author, the series or the ISBN (case and punctuation ignored). An empty query lists all books, newest first.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "query": {"type": "string", "description": "Words to look for; omit to list everything."},
                    "limit": {"type": "integer", "minimum": 1, "maximum": 200, "default": 50},
                    "offset": {"type": "integer", "minimum": 0, "default": 0}
                },
                "additionalProperties": false
            },
            "annotations": {"readOnlyHint": true}
        },
        {
            "name": "get_book",
            "description": "Get the full metadata of one book by id (as returned by search_books).",
            "inputSchema": {
                "type": "object",
                "properties": {"id": {"type": "integer"}},
                "required": ["id"],
                "additionalProperties": false
            },
            "annotations": {"readOnlyHint": true}
        },
        {
            "name": "update_book",
            "description": "Edit a book's metadata. Only pass the fields to change; omitted fields stay as they are. `authors` replaces the whole author list. Pass null or an empty string to clear series, series_index, publisher, isbn or description. Changes are written into the EPUB file itself and shown in the open Katalog app.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "id": {"type": "integer"},
                    "title": {"type": "string"},
                    "authors": {"type": "array", "items": {"type": "string"}, "minItems": 1},
                    "series": {"type": ["string", "null"]},
                    "series_index": {"type": ["number", "null"], "minimum": 0, "maximum": 100000},
                    "publisher": {"type": ["string", "null"]},
                    "isbn": {"type": ["string", "null"]},
                    "language": {"type": "string", "description": "Language code, e.g. en."},
                    "description": {"type": ["string", "null"]}
                },
                "required": ["id"],
                "additionalProperties": false
            }
        }
    ])
}

fn call_tool(name: &str, args: &Value) -> Result<Value, String> {
    let empty = Map::new();
    let args = match args {
        Value::Null => &empty,
        Value::Object(m) => m,
        _ => return Err("arguments must be an object".into()),
    };
    match name {
        "search_books" => search_books(args),
        "get_book" => {
            reject_unknown(args, &["id"])?;
            let lib = open_library()?;
            Ok(detail(&find(&lib, id_arg(args)?)?))
        }
        _ => update_book(args),
    }
}

fn reject_unknown(args: &Map<String, Value>, allowed: &[&str]) -> Result<(), String> {
    match args.keys().find(|k| !allowed.contains(&k.as_str())) {
        Some(k) => Err(format!("unknown argument: {k}")),
        None => Ok(()),
    }
}

fn id_arg(args: &Map<String, Value>) -> Result<i64, String> {
    args.get("id").and_then(Value::as_i64).ok_or_else(|| "id: required integer".to_string())
}

fn int_arg(args: &Map<String, Value>, key: &str, default: i64, min: i64, max: i64) -> Result<usize, String> {
    let n = match args.get(key) {
        None => default,
        Some(v) => v.as_i64().ok_or_else(|| format!("{key}: must be an integer"))?,
    };
    if !(min..=max).contains(&n) {
        return Err(format!("{key}: must be between {min} and {max}"));
    }
    Ok(n as usize)
}

fn find(lib: &Library, id: i64) -> Result<Book, String> {
    lib.get(id).map_err(|e| e.to_string())?.ok_or_else(|| format!("No book with id {id}."))
}

fn open_library() -> Result<std::sync::Arc<Library>, String> {
    let db = match std::env::var("KATALOG_DB") {
        Ok(p) => p,
        Err(_) => {
            let home = std::env::var("HOME").map_err(|_| "HOME is not set; set KATALOG_DB.".to_string())?;
            format!("{home}/Library/Containers/org.stromer.katalog/Data/Library/Application Support/Katalog/library.db")
        }
    };
    // Open, not stat: the container lets a foreign process stat the file but not read it.
    match std::fs::File::open(&db) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return Err("Katalog library not found. Open Katalog once.".into())
        }
        Err(e) if e.kind() == std::io::ErrorKind::PermissionDenied => {
            return Err("Permission denied reading the Katalog library. Run the Developer ID signed katalog-mcp inside Katalog.app, or set KATALOG_DB.".into())
        }
        _ => {}
    }
    Library::open_existing(&db).map_err(|e| e.to_string())
}

fn search_books(args: &Map<String, Value>) -> Result<Value, String> {
    reject_unknown(args, &["query", "limit", "offset"])?;
    let query = match args.get("query") {
        None | Some(Value::Null) => "",
        Some(v) => v.as_str().ok_or("query: must be a string")?,
    };
    let limit = int_arg(args, "limit", 50, 1, 200)?;
    let offset = int_arg(args, "offset", 0, 0, i64::MAX)?;
    let words: Vec<String> = query.split_whitespace().map(matching::normalize).filter(|w| !w.is_empty()).collect();

    let books = open_library()?.list().map_err(|e| e.to_string())?;
    // ponytail: linear scan over the whole catalog per call; index it if libraries reach 100k books.
    let hits: Vec<&Book> = books
        .iter()
        .filter(|b| {
            let fields: Vec<String> = std::iter::once(&b.title)
                .chain(&b.authors)
                .chain(b.series.iter())
                .chain(b.isbn.iter())
                .map(|f| matching::normalize(f))
                .collect();
            words.iter().all(|w| fields.iter().any(|f| f.contains(w.as_str())))
        })
        .collect();
    let page: Vec<Value> = hits
        .iter()
        .skip(offset)
        .take(limit)
        .map(|b| json!({"id": b.id, "title": b.title, "authors": b.authors, "series": b.series, "series_index": b.series_index}))
        .collect();
    Ok(json!({"total": hits.len(), "books": page}))
}

/// Never includes file_path or cover_path: they carry the user's home folder.
fn detail(b: &Book) -> Value {
    json!({
        "id": b.id, "title": b.title, "authors": b.authors, "series": b.series,
        "series_index": b.series_index, "isbn": b.isbn, "language": b.language,
        "publisher": b.publisher, "description": b.description, "format": b.format,
        "page_count": b.page_count, "added_at": b.added_at,
    })
}

fn update_book(args: &Map<String, Value>) -> Result<Value, String> {
    reject_unknown(
        args,
        &["id", "title", "authors", "series", "series_index", "publisher", "isbn", "language", "description"],
    )?;
    let id = id_arg(args)?;
    if args.len() == 1 {
        return Err("Nothing to change: pass at least one field.".into()); // would rewrite the EPUB for nothing
    }
    let mut patch = BookPatch::default();
    if let Some(v) = args.get("title") {
        patch.title = Some(text(v, "title")?);
    }
    if let Some(v) = args.get("language") {
        patch.language = Some(text(v, "language")?);
    }
    if let Some(v) = args.get("authors") {
        let list = v.as_array().filter(|a| !a.is_empty()).ok_or("authors: must be a non-empty array")?;
        patch.authors = Some(list.iter().map(|a| text(a, "authors")).collect::<Result<_, _>>()?);
    }
    if let Some(v) = args.get("series_index") {
        patch.series_index = Some(match v {
            Value::Null => None,
            _ => match v.as_f64() {
                Some(n) if n.is_finite() && (0.0..=100000.0).contains(&n) => Some(n),
                _ => return Err("series_index: must be null or a number between 0 and 100000".into()),
            },
        });
    }
    for (key, slot) in [
        ("series", &mut patch.series),
        ("publisher", &mut patch.publisher),
        ("isbn", &mut patch.isbn),
        ("description", &mut patch.description),
    ] {
        if let Some(v) = args.get(key) {
            *slot = Some(match v {
                Value::Null => None,
                Value::String(s) => Some(s.trim().to_string()).filter(|s| !s.is_empty()),
                _ => return Err(format!("{key}: must be a string or null")),
            });
        }
    }
    let lib = open_library()?;
    let book = lib.update_fields(id, patch).map_err(|e| e.to_string())?;
    notify_app();
    Ok(detail(&book))
}

/// A required non-empty string, trimmed.
fn text(v: &Value, key: &str) -> Result<String, String> {
    match v.as_str().map(str::trim) {
        Some(s) if !s.is_empty() => Ok(s.to_string()),
        _ => Err(format!("{key}: must be a non-empty string")),
    }
}
