//! Loopback test driver. This module isn't compiled into Lambda.
//! The parent process supplies simulated identities for $connect only. Other
//! routes use the real API Gateway event decoder, SDKs and store operations.
use super::*;
use aws_sdk_dynamodb::config::{Credentials, Region};
use std::io::{self, BufRead, Write};
use std::sync::Arc;

fn endpoint(variable: &str) -> String {
    let port: u16 = std::env::var(variable).unwrap().parse().unwrap();
    assert_ne!(port, 0);
    format!("http://127.0.0.1:{port}")
}

fn credentials() -> Credentials {
    Credentials::new("test", "test", None, None, "loopback")
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Request {
    seq: u64,
    socket: String,
    name: Option<String>,
    key: Option<String>,
    invite: Option<String>,
    body: Option<String>,
}

impl Request {
    async fn process(self, server: &Server) -> Result<()> {
        if let Some(name) = self.name {
            let admission = Admission {
                id: digest(&name),
                name,
                until: now() + 3600,
                key: self.key.ok_or("missing device key")?,
                code: self.invite.unwrap_or_default(),
            };
            return server.dispatch(&self.socket, Some(admission), None).await;
        }
        let route = if self.body.is_some() {
            "$default"
        } else {
            "$disconnect"
        };
        let invocation: Invocation = serde_json::from_value(json!({
            "requestContext":{"apiId":server.api,"stage":"pilot",
                              "routeKey":route,"connectionId":self.socket},
            "body":self.body, "isBase64Encoded":false
        }))
        .unwrap();
        let Invocation::Gateway(e) = invocation else {
            unreachable!()
        };
        match server.respond(&e).await {
            200 | 400 => Ok(()), // A rejected command already got its callback.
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
        client: String::new(),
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
