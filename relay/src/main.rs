use std::{thread, time::Duration};
use steno_relay::telemetry::METRICS;

fn main() -> std::io::Result<()> {
    if std::env::args().nth(1).as_deref() == Some("--probe") {
        if !steno_relay::probe() {
            std::process::exit(1)
        }
        println!("Ready");
        return Ok(());
    }
    let listener = std::net::TcpListener::bind(steno_relay::ADDRESS)?;
    const WORKERS: usize = 4;
    eprintln!(
        "{}",
        serde_json::json!({
            "event":"relay.started", "schema":1, "mode":"loopback_status", "workers":WORKERS
        })
    );
    thread::spawn(|| loop {
        thread::sleep(Duration::from_secs(15));
        eprintln!("{}", METRICS.snapshot());
    });
    // Bound the number of simultaneous handshakes even with slow local clients.
    thread::scope(|scope| {
        for _ in 0..WORKERS {
            scope.spawn(|| {
                for stream in listener.incoming() {
                    match stream {
                        Ok(stream) => {
                            steno_relay::serve(stream);
                        }
                        Err(_) => {
                            METRICS.accept_failed();
                            thread::sleep(Duration::from_millis(100));
                        }
                    }
                }
            });
        }
    });
    Ok(())
}
