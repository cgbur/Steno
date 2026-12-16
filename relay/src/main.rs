fn main() -> std::io::Result<()> {
    if std::env::args().nth(1).as_deref() == Some("--probe") {
        if !steno_relay::probe() {
            std::process::exit(1)
        }
        println!("Ready");
        return Ok(());
    }
    let listener = std::net::TcpListener::bind(steno_relay::ADDRESS)?;
    println!("Status only on ws://{}", listener.local_addr()?);
    for stream in listener.incoming().flatten() {
        steno_relay::serve(stream);
    }
    Ok(())
}
