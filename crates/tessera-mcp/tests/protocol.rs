use rmcp::ServiceExt;
use serde_json::{Value, json};
use tessera_mcp::{Console, Server};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

async fn send<W: tokio::io::AsyncWrite + Unpin>(writer: &mut W, value: Value) {
    writer
        .write_all(format!("{value}\n").as_bytes())
        .await
        .unwrap();
    writer.flush().await.unwrap();
}
async fn receive<R: tokio::io::AsyncBufRead + Unpin>(reader: &mut R) -> Value {
    let mut line = String::new();
    tokio::time::timeout(
        std::time::Duration::from_secs(20),
        reader.read_line(&mut line),
    )
    .await
    .unwrap()
    .unwrap();
    serde_json::from_str(&line).unwrap()
}
async fn initialize<R: tokio::io::AsyncBufRead + Unpin, W: tokio::io::AsyncWrite + Unpin>(
    reader: &mut R,
    writer: &mut W,
) {
    send(writer,json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"test","version":"1"}}})).await;
    let response = receive(reader).await;
    assert_eq!(response["id"], 1);
    assert!(
        response["result"]["capabilities"]["tools"].is_object(),
        "{response}"
    );
    send(
        writer,
        json!({"jsonrpc":"2.0","method":"notifications/initialized"}),
    )
    .await;
}
#[tokio::test]
async fn memory_initialize_list_call_bad_schema_compare_and_resources() {
    let dir = tempfile::tempdir().unwrap();
    let photo = dir.path().join("photo.jpg");
    image::RgbImage::from_pixel(16, 16, image::Rgb([100, 120, 90]))
        .save(&photo)
        .unwrap();
    let mut console = Console::open(dir.path().join("app")).unwrap();
    let image = console.open_image(&photo).unwrap();
    let server = Server::new(console);
    let (client, transport) = tokio::io::duplex(1 << 20);
    let task = tokio::spawn(async move {
        server
            .serve(transport)
            .await
            .unwrap()
            .waiting()
            .await
            .unwrap();
    });
    let (reader, mut writer) = tokio::io::split(client);
    let mut reader = BufReader::new(reader);
    initialize(&mut reader, &mut writer).await;
    send(
        &mut writer,
        json!({"jsonrpc":"2.0","id":2,"method":"tools/list"}),
    )
    .await;
    let list = receive(&mut reader).await;
    let tools = list["result"]["tools"].as_array().unwrap();
    assert_eq!(tools.len(), tessera_mcp::schema::tools().len());
    for name in engine_api::tools::ToolCall::NAMES {
        assert!(tools.iter().any(|t| t["name"] == name));
    }
    assert!(tools.iter().all(|t| t["inputSchema"]["type"] == "object"));
    for (id, args) in [
        (3, json!({"image":image,"exposure":"bright"})),
        (4, json!({"exposure":1})),
        (5, json!({"image":image,"typo":1})),
    ] {
        send(&mut writer,json!({"jsonrpc":"2.0","id":id,"method":"tools/call","params":{"name":"set_tone","arguments":args}})).await;
        assert_eq!(receive(&mut reader).await["error"]["code"], -32602);
    }
    send(&mut writer,json!({"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"set_tone","arguments":{"image":image,"exposure":0.5,"rationale":"Lift","group":2}}})).await;
    assert_eq!(receive(&mut reader).await["result"]["isError"], false);
    send(&mut writer,json!({"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"compare","arguments":{"image_a":image,"image_b":image}}})).await;
    let response = receive(&mut reader).await;
    let content = response["result"]["content"].as_array().unwrap();
    assert_eq!(content.iter().filter(|c| c["type"] == "image").count(), 2);
    send(
        &mut writer,
        json!({"jsonrpc":"2.0","id":8,"method":"resources/list"}),
    )
    .await;
    assert!(
        receive(&mut reader).await["result"]["resources"]
            .as_array()
            .unwrap()
            .len()
            >= 3
    );
    for (id, kind) in [(9, "render"), (10, "histogram")] {
        send(&mut writer,json!({"jsonrpc":"2.0","id":id,"method":"resources/read","params":{"uri":format!("tessera://images/{image}/{kind}")}})).await;
        let result = receive(&mut reader).await;
        assert_eq!(result["result"]["contents"][0]["mimeType"], "image/png");
        assert!(
            result["result"]["contents"][0]["blob"]
                .as_str()
                .unwrap()
                .len()
                > 20
        );
    }
    drop(writer);
    drop(reader);
    tokio::time::timeout(std::time::Duration::from_secs(5), task)
        .await
        .unwrap()
        .unwrap();
}
#[tokio::test]
async fn spawned_stdio_lists_tools_without_stdout_noise() {
    let dir = tempfile::tempdir().unwrap();
    let mut child = tokio::process::Command::new(env!("CARGO_BIN_EXE_tessera-mcp"))
        .arg("--app-dir")
        .arg(dir.path())
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::inherit())
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    let mut writer = child.stdin.take().unwrap();
    let mut reader = BufReader::new(child.stdout.take().unwrap());
    initialize(&mut reader, &mut writer).await;
    send(
        &mut writer,
        json!({"jsonrpc":"2.0","id":2,"method":"tools/list"}),
    )
    .await;
    assert_eq!(
        receive(&mut reader).await["result"]["tools"]
            .as_array()
            .unwrap()
            .len(),
        tessera_mcp::schema::tools().len()
    );
    drop(writer);
    assert!(
        tokio::time::timeout(std::time::Duration::from_secs(5), child.wait())
            .await
            .unwrap()
            .unwrap()
            .success()
    );
}

#[tokio::test]
async fn registry_discovers_and_dispatches_the_same_headless_commands() {
    let dir = tempfile::tempdir().unwrap();
    let console = Console::open(dir.path()).unwrap();
    let (client, transport) = tokio::io::duplex(1 << 20);
    let task = tokio::spawn(async move {
        Server::new(console)
            .serve(transport)
            .await
            .unwrap()
            .waiting()
            .await
            .unwrap();
    });
    let (reader, mut writer) = tokio::io::split(client);
    let mut reader = BufReader::new(reader);
    initialize(&mut reader, &mut writer).await;
    send(
        &mut writer,
        json!({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"commands"}}),
    )
    .await;
    let list = receive(&mut reader).await;
    let registry: Value =
        serde_json::from_str(list["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
    let specs = registry["commands"].as_array().unwrap();
    for name in engine_api::tools::ToolCall::NAMES {
        let matches: Vec<_> = specs.iter().filter(|spec| spec["id"] == name).collect();
        assert_eq!(matches.len(), 1, "{name}");
        assert_eq!(matches[0]["inputSchema"]["type"], "object");
    }
    for (i, name, arguments) in [
        (
            3,
            "command",
            json!({"command":"list_images","params":{"query":false}}),
        ),
        (4, "command", json!({"command":"list_images","params":[]})),
        (5, "command", json!({"command":"made_up"})),
    ] {
        send(&mut writer, json!({"jsonrpc":"2.0","id":i,"method":"tools/call","params":{"name":name,"arguments":arguments}})).await;
        assert_eq!(receive(&mut reader).await["error"]["code"], -32602);
    }
    let mut results = Vec::new();
    for (id, name, arguments) in [
        (6, "list_images", json!({})),
        (7, "command", json!({"command":"list_images"})),
    ] {
        send(&mut writer, json!({"jsonrpc":"2.0","id":id,"method":"tools/call","params":{"name":name,"arguments":arguments}})).await;
        results.push(receive(&mut reader).await["result"].clone());
    }
    assert_eq!(results[0]["isError"], false);
    assert_eq!(results[0], results[1]);
    drop(writer);
    drop(reader);
    task.await.unwrap();
}

#[cfg(unix)]
#[tokio::test]
async fn attached_mcp_routes_commands_and_returns_screenshot_as_image_content() {
    use std::io::{BufRead, Write};
    use std::os::unix::net::UnixListener;

    let dir = tempfile::Builder::new().prefix("tc").tempdir().unwrap();
    let path = dir.path().join("app.sock");
    let socket = UnixListener::bind(&path).unwrap();
    let mock = std::thread::spawn(move || {
        for (command, params, reply) in [
            (
                "commands",
                json!({}),
                json!({"ok":{"commands":[{"id":"workspace.mode"}]}}),
            ),
            (
                "workspace.mode",
                json!({"mode":"edit"}),
                json!({"ok":{"dispatched":true}}),
            ),
            (
                "workspace.mode",
                json!({"mode":false}),
                json!({"error":{"code":"invalid_params","message":"Expected mode string"}}),
            ),
            (
                "screenshot",
                json!({}),
                json!({"ok":{"mime_type":"image/png","data":"aW1hZ2U="}}),
            ),
        ] {
            let (mut stream, _) = socket.accept().unwrap();
            let mut line = String::new();
            std::io::BufReader::new(&stream)
                .read_line(&mut line)
                .unwrap();
            assert_eq!(
                serde_json::from_str::<Value>(&line).unwrap(),
                json!({"version":1,"command":command,"params":params})
            );
            writeln!(stream, "{reply}").unwrap();
        }
    });
    let server = Server::attached(tessera_mcp::AppConnection::new(path));
    let (client, transport) = tokio::io::duplex(1 << 16);
    let task = tokio::spawn(async move {
        server
            .serve(transport)
            .await
            .unwrap()
            .waiting()
            .await
            .unwrap();
    });
    let (reader, mut writer) = tokio::io::split(client);
    let mut reader = BufReader::new(reader);
    initialize(&mut reader, &mut writer).await;
    send(
        &mut writer,
        json!({"jsonrpc":"2.0","id":2,"method":"tools/list"}),
    )
    .await;
    let list = receive(&mut reader).await;
    let names: Vec<_> = list["result"]["tools"]
        .as_array()
        .unwrap()
        .iter()
        .map(|tool| tool["name"].as_str().unwrap())
        .collect();
    assert_eq!(names, ["commands", "command", "controls", "screenshot"]);
    for (id, name, arguments) in [
        (3, "commands", json!({})),
        (
            4,
            "command",
            json!({"command":"workspace.mode","params":{"mode":"edit"}}),
        ),
        (
            5,
            "command",
            json!({"command":"workspace.mode","params":{"mode":false}}),
        ),
        (6, "screenshot", json!({})),
    ] {
        send(&mut writer, json!({"jsonrpc":"2.0","id":id,"method":"tools/call","params":{"name":name,"arguments":arguments}})).await;
        let response = receive(&mut reader).await;
        match id {
            3 => assert!(
                response["result"]["content"][0]["text"]
                    .as_str()
                    .unwrap()
                    .contains("workspace.mode")
            ),
            4 => assert_eq!(response["result"]["isError"], false),
            5 => assert_eq!(response["error"]["code"], -32602),
            6 => assert_eq!(
                response["result"]["content"][0],
                json!({"type":"image","mimeType":"image/png","data":"aW1hZ2U="})
            ),
            _ => unreachable!(),
        }
    }
    drop(writer);
    drop(reader);
    task.await.unwrap();
    mock.join().unwrap();
}
