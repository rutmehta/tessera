use rmcp::ServiceExt;
use std::path::PathBuf;
#[tokio::main]
async fn main() -> std::process::ExitCode {
    match run().await {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("tessera-mcp: {error}");
            std::process::ExitCode::FAILURE
        }
    }
}
async fn run() -> Result<(), Box<dyn std::error::Error>> {
    const USAGE: &str = "Usage: tessera-mcp (--app-dir <directory> | --connect <socket>)";
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    let server = match args.as_slice() {
        [option] if option == "--help" || option == "-h" => {
            eprintln!("{USAGE}\nMCP JSON-RPC over stdin/stdout.");
            return Ok(());
        }
        [option, path] if option == "--app-dir" => {
            tessera_mcp::Server::new(tessera_mcp::Console::open(PathBuf::from(path))?)
        }
        [option, path] if option == "--connect" => {
            tessera_mcp::Server::attached(tessera_mcp::AppConnection::new(path))
        }
        _ => return Err(USAGE.into()),
    };
    server
        .serve(rmcp::transport::stdio())
        .await?
        .waiting()
        .await?;
    Ok(())
}
