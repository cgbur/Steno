// Exercise the app's C bridge, actual stdio process, Unix socket and SQLCipher.
use serde_json::{json, Value};
use std::{
    ffi::{CStr, CString},
    io::{BufRead, BufReader, Write},
    process::{Command, Stdio},
};
use steno_mac::{st_free, st_history, st_history_open};

fn db(q: Value) -> Option<Value> {
    let input = CString::new(q.to_string()).unwrap();
    unsafe {
        let out = st_history(input.as_ptr());
        if out.is_null() {
            return None;
        }
        let value = serde_json::from_slice(CStr::from_ptr(out).to_bytes()).unwrap();
        st_free(out);
        Some(value)
    }
}
#[test]
fn read_only_handoff() {
    let temp = tempfile::tempdir().unwrap();
    let path = CString::new(temp.path().join("test.db").as_os_str().as_encoded_bytes()).unwrap();
    let key = [38; 32];
    assert!(unsafe { st_history_open(path.as_ptr(), key.as_ptr(), true) });
    let write = |q| db(q).unwrap()["id"].as_i64().unwrap();
    let grant = |scope| db(json!({"op":"grant","text":scope,"id":1}));
    write(json!({"op":"session","unixMS":10}));
    let first = write(json!({"op":"phrase","id":1,"unixMS":11,"text":"approved sample","ms":1}));
    write(json!({"op":"note","id":1,"unixMS":12,"text":"excluded note"}));
    let second = write(json!({"op":"phrase","id":1,"unixMS":13,"text":"excluded speech","ms":2}));
    write(json!({"op":"mark","id":first}));
    assert!(grant("speech").is_none());
    for i in 0..30 {
        write(json!({"op":"phrase","id":1,"unixMS":14+i,"text":format!("item {i}"),"ms":3+i}));
    }
    write(json!({"op":"stop","id":1}));
    let other = write(json!({"op":"session","unixMS":100}));
    write(json!({"op":"phrase","id":other,"unixMS":110,"text":"excluded transcript","ms":1}));
    write(json!({"op":"stop","id":other}));
    assert!(grant("library").is_none());
    let token = grant("bookmarks").unwrap()["reference"]
        .as_str()
        .unwrap()
        .to_owned();
    let program = std::env::var_os("STENO_MCP_TEST_BIN")
        .unwrap_or_else(|| env!("CARGO_BIN_EXE_steno-mcp").into());
    let mut child = Command::new(program)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let mut input = child.stdin.take().unwrap();
    let mut output = BufReader::new(child.stdout.take().unwrap());
    let mut rpc = |method: &str, params: Value| {
        let mut req = json!({"jsonrpc":"2.0","method":method,"params":params});
        if !method.starts_with("notifications/") {
            req["id"] = json!(1);
        }
        writeln!(input, "{req}").unwrap();
        if req.get("id").is_none() {
            return Value::Null;
        }
        let mut line = String::new();
        assert!(output.read_line(&mut line).unwrap() > 0);
        assert!(!line.contains(&token));
        serde_json::from_str::<Value>(&line).unwrap()
    };
    assert!(rpc("tools/list", json!({})).get("error").is_some());
    assert_eq!(
        rpc(
            "initialize",
            json!({"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}})
        )["result"]["protocolVersion"],
        "2025-11-25"
    );
    rpc("notifications/initialized", json!({}));
    assert_eq!(
        rpc("tools/list", json!({}))["result"]["tools"]
            .as_array()
            .unwrap()
            .len(),
        2
    );
    let mut run =
        |tool: &str, args: Value| rpc("tools/call", json!({"name":tool,"arguments":args}));
    assert!(run("steno_delete", json!({})).get("error").is_some());
    assert!(run("steno_read", json!({"reference":token,"parent":other}))
        .get("error")
        .is_some());
    let mut bad = token.clone().into_bytes();
    *bad.last_mut().unwrap() = if bad.last() == Some(&b'a') {
        b'b'
    } else {
        b'a'
    };
    assert_eq!(
        run(
            "steno_read",
            json!({"reference":String::from_utf8(bad).unwrap()})
        )["result"]["isError"],
        true
    );
    let parse = |r: Value| {
        serde_json::from_str::<Value>(r["result"]["content"][0]["text"].as_str().unwrap()).unwrap()
    };
    write(json!({"op":"mark","id":second}));
    let r = parse(run("steno_read", json!({"reference":token})));
    assert_eq!(r["phrases"].as_array().unwrap().len(), 1);
    assert_eq!(r["phrases"][0]["text"], "approved sample");
    write(json!({"op":"edit","id":first,"text":"corrected words"}));
    let r = parse(run(
        "steno_search",
        json!({"reference":token,"query":"CORRECTED"}),
    ));
    assert_eq!(r["phrases"][0]["text"], "corrected words");
    write(json!({"op":"unmark","id":first}));
    assert_eq!(
        parse(run("steno_read", json!({"reference":token})))["phrases"],
        json!([])
    );
    write(json!({"op":"mark","id":first}));
    write(json!({"op":"redact","id":first}));
    assert_eq!(
        parse(run("steno_read", json!({"reference":token})))["phrases"],
        json!([])
    );
    let replacement = grant("speech").unwrap()["reference"].clone();
    assert_eq!(
        run("steno_read", json!({"reference":token}))["result"]["isError"],
        true
    );
    let r = parse(run("steno_read", json!({"reference":replacement})));
    assert_eq!(r["nextOffset"], 25);
    assert!(
        !r.to_string().contains("excluded note") && !r.to_string().contains("excluded transcript")
    );
    let r = parse(run(
        "steno_read",
        json!({"reference":replacement,"offset":25}),
    ));
    assert_eq!(r["phrases"].as_array().unwrap().len(), 6);
    assert_eq!(r["nextOffset"], Value::Null);
    db(json!({"op":"revoke"})).unwrap();
    assert_eq!(
        run("steno_read", json!({"reference":replacement}))["result"]["isError"],
        true
    );
    let last = grant("speech").unwrap()["reference"].clone();
    assert!(unsafe { st_history_open(path.as_ptr(), key.as_ptr(), false) });
    assert_eq!(
        run("steno_read", json!({"reference":last}))["result"]["isError"],
        true
    );
    let deleted = grant("speech").unwrap()["reference"].clone();
    write(json!({"op":"delete","id":1}));
    assert_eq!(
        parse(run("steno_read", json!({"reference":deleted})))["phrases"],
        json!([])
    );
    assert!(grant("speech").is_none());
    drop(input);
    assert!(child.wait_with_output().unwrap().stderr.is_empty());
}
