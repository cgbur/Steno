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
fn shared(q: Value) -> Option<Value> {
    let input = CString::new(q.to_string()).unwrap();
    unsafe {
        let out = steno_mac::st_grant_shared(input.as_ptr());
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
    write(json!({"op":"setPeople","id":1,"names":["Private Label"]}));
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
        assert!(!line.contains("Private Label"));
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
        3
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
    assert!(token.starts_with("steno://thread/"));
    let details = parse(run("steno_thread", json!({"reference":token})));
    assert_eq!(details["scope"], "bookmarks");
    assert_eq!(details["state"], "finished");
    assert_eq!(details["phraseCount"], 1);
    assert!(!details.to_string().contains("approved sample"));
    assert!(run("steno_thread", json!({"reference":token,"offset":0}))
        .get("error")
        .is_some());
    write(json!({"op":"mark","id":second}));
    let r = parse(run("steno_read", json!({"reference":token})));
    assert_eq!(r["phrases"].as_array().unwrap().len(), 1);
    assert_eq!(r["phrases"][0]["text"], "approved sample");
    assert_eq!(r["phrases"][0]["source"], "local");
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
    let live = write(json!({"op":"session","unixMS":500}));
    let read_link = || db(json!({"op":"grant","id":live,"text":"snapshot"}));
    assert!(read_link().is_none());
    write(json!({"op":"note","id":live,"text":"not speech","unixMS":501}));
    assert!(read_link().is_none());
    let mut rows = vec![];
    for i in 0..28 {
        rows.push(write(
            json!({"op":"phrase","id":live,"unixMS":502+i,"ms":i+2,"text":format!("Live {i}")}),
        ));
    }
    let snap = read_link().unwrap()["reference"].clone();
    // A late finalization with earlier onset must stay outside this grant.
    write(json!({"op":"phrase","id":live,"unixMS":501,"ms":1,"text":"Never authorized"}));
    let details = parse(run("steno_thread", json!({"reference":snap})));
    assert_eq!(details["phraseCount"], 28);
    assert_eq!(details["state"], "live");
    assert_eq!(details["kind"], "personal");
    assert_eq!(details["firstElapsedMs"], 2);
    assert_eq!(details["lastElapsedMs"], 29);
    assert!(details.get("phrases").is_none());
    assert!(details["expiresUnixMs"].is_number());
    for name in ["steno_read", "steno_search"] {
        let mut args = json!({"reference":snap,"fromMs":4,"untilMs":6});
        if name == "steno_search" {
            args["query"] = json!("live");
        }
        let range = parse(run(name, args));
        assert_eq!(range["phrases"].as_array().unwrap().len(), 2);
        assert_eq!(range["phrases"][0]["text"], "Live 2");
        assert_eq!(range["phrases"][1]["text"], "Live 3");
    }
    for (from, until) in [(0, 0), (4, 2), (-1, 3)] {
        assert!(run(
            "steno_read",
            json!({"reference":snap,"fromMs":from,"untilMs":until})
        )
        .get("error")
        .is_some());
    }
    let first_page = parse(run("steno_read", json!({"reference":snap})));
    assert_eq!(first_page["scope"], "snapshot");
    assert_eq!(first_page["phrases"][0]["text"], "Live 0");
    assert_eq!(first_page["nextOffset"], 25);
    write(json!({"op":"redact","id":rows[0]}));
    write(json!({"op":"edit","id":rows[25],"text":"Revised 25"}));
    let info = parse(run("steno_thread", json!({"reference":snap})));
    assert_eq!(info["phraseCount"], 27);
    assert_eq!(info["firstElapsedMs"], 3);
    let last_page = parse(run(
        "steno_read",
        json!({"reference":snap,"offset":first_page["nextOffset"]}),
    ));
    assert_eq!(last_page["phrases"][0]["text"], "Revised 25");
    assert_eq!(last_page["phrases"].as_array().unwrap().len(), 3);
    for query in [
        "Never authorized",
        "not speech",
        "Live 0",
        "excluded transcript",
    ] {
        assert_eq!(
            parse(run("steno_search", json!({"reference":snap,"query":query})))["phrases"],
            json!([])
        );
    }
    write(json!({"op":"stop","id":live}));
    assert!(read_link().is_none());
    assert_eq!(
        run("steno_read", json!({"reference":snap}))["result"]["isError"],
        true
    );
    let meeting = write(json!({"op":"session","text":"Testing","unixMS":2000}));
    write(
        json!({"op":"phrase","id":meeting,"text":"Later","unixMS":2500,"ms":500,"source":"Microphone"}),
    );
    write(
        json!({"op":"phrase","id":meeting,"text":"Earlier","unixMS":2100,"ms":100,"source":"Meeting audio"}),
    );
    write(json!({"op":"stop","id":meeting,"ms":700}));
    assert!(unsafe { st_history_open(path.as_ptr(), key.as_ptr(), false) });
    let link = db(json!({"op":"grant","text":"speech","id":meeting})).unwrap();
    let read = parse(run("steno_read", json!({"reference":link["reference"]})));
    assert_eq!(read["phrases"][0]["source"], "Meeting audio");
    assert_eq!(read["phrases"][0]["text"], "Earlier");
    assert_eq!(read["phrases"][1]["source"], "Microphone");
    assert_eq!(read["phrases"][1]["text"], "Later");
    let demo = |op: &str| {
        let cmd = CString::new(op).unwrap();
        unsafe {
            let out = steno_mac::st_mail_demo(cmd.as_ptr());
            if out.is_null() {
                return Value::Null;
            }
            let value = serde_json::from_slice(CStr::from_ptr(out).to_bytes()).unwrap();
            st_free(out);
            value
        }
    };
    assert_eq!(demo("start")["stage"], "writing");
    assert!(demo("grant").is_null());
    assert!(demo("receive").is_null());
    assert_eq!(demo("correct")["rows"][0]["edited"], true);
    assert!(demo("redact")["rows"][2]["text"].is_null());
    assert_eq!(demo("close")["stage"], "waiting");
    assert!(demo("grant").is_null());
    let copy = demo("receive");
    assert_eq!(copy["stage"], "received");
    let link = demo("grant")["reference"].as_str().unwrap().to_string();
    let details = parse(run("steno_thread", json!({"reference":link})));
    assert_eq!(details["kind"], "offline-demo");
    assert_eq!(details["phraseCount"], 3);
    let delivered = parse(run("steno_read", json!({"reference":link})));
    assert_eq!(delivered["phrases"][0]["source"], "Maya");
    assert_eq!(delivered["phrases"][1]["source"], "Leo");
    assert!(delivered["phrases"][0]["text"]
        .as_str()
        .unwrap()
        .contains("nine thirty"));
    assert!(!delivered.to_string().contains("BLUEBIRD"));
    assert_eq!(
        parse(run(
            "steno_search",
            json!({"reference":link,"query":"bluebird"})
        ))["phrases"],
        json!([])
    );
    demo("end");
    assert_eq!(
        run("steno_read", json!({"reference":link}))["result"]["isError"],
        true
    );
    // Shared snapshots use the same single-approval boundary, even when
    // private history is open and an earlier personal grant is still valid.
    let personal =
        db(json!({"op":"grant","id":other,"text":"speech"})).unwrap()["reference"].clone();
    let rows = (0..27)
        .rev()
        .map(|i| {
            let speaker = if i % 2 == 0 { "First" } else { "Second" };
            json!({
                "speaker": speaker,
                "text": format!("Shared {i}"),
                "ms": i * 100,
                "unixMS": 1000 + i * 100
            })
        })
        .collect::<Vec<_>>();
    let g = shared(json!({"live":true,"rows":rows})).unwrap();
    let link = g["reference"].clone();
    assert_eq!(g["lifetime"], 900);
    assert_eq!(
        run("steno_read", json!({"reference":personal}))["result"]["isError"],
        true
    );
    for bad in [
        json!({"live":true,"rows":[]}),
        json!({"live":true,"rows":[{"text":"redacted","speaker":"First","ms":0,"unixMS":10,"redacted":true}]}),
        json!({"live":true,"rows":[{"text":"negative","speaker":"First","ms":-2,"unixMS":10}]}),
        json!({"live":true,"rows":[{"text":"unknown","ms":0,"unixMS":10}]}),
    ] {
        assert!(shared(bad).is_none());
    }
    let info = parse(run("steno_thread", json!({"reference":link})));
    assert_eq!(info["scope"], "snapshot");
    assert_eq!(info["state"], "live");
    assert_eq!(info["phraseCount"], 27);
    assert_eq!(info["kind"], "shared");
    assert!(info.get("phrases").is_none());
    let page = parse(run("steno_read", json!({"reference":link})));
    assert_eq!(page["phrases"][0]["source"], "First");
    assert_eq!(page["phrases"][0]["unixMs"], 1000);
    assert_eq!(page["nextOffset"], 25);
    let last = parse(run("steno_read", json!({"reference":link,"offset":25})));
    assert_eq!(last["phrases"].as_array().unwrap().len(), 2);
    assert_eq!(last["phrases"][0]["source"], "Second");
    assert_eq!(last["phrases"][0]["text"], "Shared 25");
    assert_eq!(
        parse(run(
            "steno_search",
            json!({"reference":link,"query":"excluded transcript"})
        ))["phrases"],
        json!([])
    );
    let range = parse(run(
        "steno_search",
        json!({"reference":link,"query":"SHARED","fromMs":100,"untilMs":200}),
    ));
    assert_eq!(range["phrases"].as_array().unwrap().len(), 1);
    assert_eq!(range["phrases"][0]["text"], "Shared 1");
    let finished = shared(
        json!({"live":false,"rows":[{"speaker":"Third","text":"Only this","ms":0,"unixMS":1000}]}),
    )
    .unwrap()["reference"]
        .clone();
    assert_eq!(
        run("steno_read", json!({"reference":link}))["result"]["isError"],
        true
    );
    let only = parse(run("steno_read", json!({"reference":finished})));
    assert_eq!(only["state"], "finished");
    assert_eq!(only["kind"], "shared");
    assert_eq!(only["scope"], "speech");
    assert_eq!(only["phrases"].as_array().unwrap().len(), 1);
    assert_eq!(only["phrases"][0]["text"], "Only this");
    steno_mac::st_revoke_agent();
    assert_eq!(
        run("steno_read", json!({"reference":finished}))["result"]["isError"],
        true
    );
    drop(input);
    assert!(child.wait_with_output().unwrap().stderr.is_empty());
}
