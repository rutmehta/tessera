use serde::Deserialize;
use serde_json::Value;
use std::{
    io,
    path::{Path, PathBuf},
};

#[derive(Clone)]
pub struct AppConnection(PathBuf);

#[derive(Debug, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AppReply {
    Ok(Value),
    Error { code: String, message: String },
}

impl AppConnection {
    pub fn new(path: impl AsRef<Path>) -> Self {
        Self(path.as_ref().to_owned())
    }

    #[cfg(unix)]
    pub fn call(&self, command: &str, params: Value) -> io::Result<AppReply> {
        use std::{
            io::{BufRead, BufReader, Read, Write},
            os::unix::net::UnixStream,
            time::Duration,
        };
        const MAX_REQUEST: usize = 1024 * 1024;
        const MAX_REPLY: u64 = 32 * 1024 * 1024;
        if !params.is_object() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "command parameters must be a JSON object",
            ));
        }
        let mut request = serde_json::to_vec(&serde_json::json!({
            "version": 1, "command": command, "params": params
        }))?;
        if request.len() > MAX_REQUEST {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "app request exceeds 1 MiB",
            ));
        }
        request.push(b'\n');
        let mut stream = UnixStream::connect(&self.0).map_err(|e| {
            io::Error::new(
                e.kind(),
                format!("cannot connect to Tessera at {}: {e}", self.0.display()),
            )
        })?;
        stream.set_read_timeout(Some(Duration::from_secs(45)))?;
        stream.set_write_timeout(Some(Duration::from_secs(5)))?;
        stream.write_all(&request)?;
        let mut line = Vec::new();
        BufReader::new(stream)
            .take(MAX_REPLY + 1)
            .read_until(b'\n', &mut line)?;
        if line.pop() != Some(b'\n') {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "incomplete app reply or reply exceeds 32 MiB",
            ));
        }
        Ok(serde_json::from_slice(&line)?)
    }

    #[cfg(not(unix))]
    pub fn call(&self, _: &str, _: Value) -> io::Result<AppReply> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            format!(
                "app attachment at {} requires Unix sockets",
                self.0.display()
            ),
        ))
    }
}
