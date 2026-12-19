//! Loopback test driver. This module isn't compiled into Lambda.
//! The parent process supplies an ephemeral test issuer and SDK endpoints.
//! All routes pass through the production event decoder and handler.
use super::*;
use aws_sdk_dynamodb::config::{Credentials, Region};
use std::io::{self, BufRead, Write};
use std::sync::Arc;

fn endpoint(variable: &str) -> String {
    let port: u16 = std::env::var(variable).unwrap().parse().unwrap();
    assert_ne!(port, 0);
    format!("http://127.0.0.1:{port}")
}

pub(super) fn certificates() -> String {
    format!("{}/oauth2/v3/certs", endpoint("TEST_GATEWAY_PORT"))
}

fn credentials() -> Credentials {
    Credentials::new("test", "test", None, None, "loopback")
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Request {
    seq: u64,
    socket: String,
    headers: Option<HashMap<String, String>>,
    body: Option<String>,
}

impl Request {
    async fn process(self, server: &Server) -> Result<()> {
        let route = if self.headers.is_some() {
            "$connect"
        } else if self.body.is_some() {
            "$default"
        } else {
            "$disconnect"
        };
        let invocation: Invocation = serde_json::from_value(json!({
            "requestContext":{"apiId":server.api,"stage":"pilot",
                              "routeKey":route,"connectionId":self.socket},
            "headers":self.headers, "body":self.body, "isBase64Encoded":false
        }))
        .unwrap();
        let Invocation::Gateway(e) = invocation else {
            unreachable!()
        };
        match server.respond(&e).await {
            200 | 400 => Ok(()), // A rejected command already got its callback.
            403 => Err("admission"),
            _ => Err("unexpected route failure"),
        }
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 3)]
#[ignore = "tests/test-workspace.sh starts local SDK endpoints and supplies input"]
async fn loopback() {
    let db = Db::from_conf(
        aws_sdk_dynamodb::config::Builder::new()
            .behavior_version_latest()
            .region(Region::new("us-west-2"))
            .credentials_provider(credentials())
            .endpoint_url(endpoint("TEST_DDB_PORT"))
            .build(),
    );
    let gateway = Gateway::from_conf(
        aws_sdk_apigatewaymanagement::config::Builder::new()
            .behavior_version_latest()
            .region(Region::new("us-west-2"))
            .credentials_provider(credentials())
            .endpoint_url(endpoint("TEST_GATEWAY_PORT"))
            .build(),
    );
    let server = Arc::new(Server {
        db,
        gateway,
        table: "test-steno".into(),
        api: "simulation".into(),
        client: "simulation-client".into(),
        bootstrap: digest(&digest("fixture")),
        retention_days: DEFAULT_DAYS,
        http: reqwest::Client::new(),
    });
    println!("\nWIRE_READY");
    io::stdout().flush().unwrap();
    let mut tasks = tokio::task::JoinSet::new();
    for line in io::stdin().lock().lines() {
        let v: Request = serde_json::from_str(&line.unwrap()).unwrap();
        let s = server.clone();
        tasks.spawn(async move {
            let seq = v.seq;
            let status = match v.process(&s).await {
                Ok(()) => "ok",
                Err(reason) => reason,
            };
            println!("WIRE {seq} {status}");
            io::stdout().flush().unwrap();
        });
        while let Some(task) = tasks.try_join_next() {
            task.unwrap()
        }
    }
    while let Some(task) = tasks.join_next().await {
        task.unwrap()
    }
}
