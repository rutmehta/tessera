use crate::{AppConnection, AppReply, Console, schema};
use base64::Engine as _;
use engine_api::{
    EngineError,
    id::DocumentId,
    tools::{
        DocumentToolCall, DocumentToolOutput, DocumentToolRequest, DocumentToolResponse,
        LibraryToolCall, LibraryToolRequest, ToolCall, ToolRequest, ToolResponse,
    },
};
use rmcp::{ErrorData, RoleServer, ServerHandler, model::*, service::RequestContext};
use serde::de::DeserializeOwned;
use serde_json::{Value, json};
use std::sync::{Arc, Mutex};

/// MCP front end. Blocking engine work runs off the async transport thread, and
/// one mutex serializes mutations and comparisons within this server instance.
#[derive(Clone)]
pub struct Server {
    target: Target,
}

#[derive(Clone)]
enum Target {
    Headless(Arc<Mutex<Console>>),
    Attached(AppConnection),
}
impl Server {
    pub fn new(console: Console) -> Self {
        Self {
            target: Target::Headless(Arc::new(Mutex::new(console))),
        }
    }
    pub fn attached(connection: AppConnection) -> Self {
        Self {
            target: Target::Attached(connection),
        }
    }
    async fn with_console<T: Send + 'static>(
        &self,
        f: impl FnOnce(&mut Console) -> Result<T, ErrorData> + Send + 'static,
    ) -> Result<T, ErrorData> {
        let Target::Headless(console) = &self.target else {
            return Err(ErrorData::invalid_params(
                "catalog resources are not available in app-attached mode",
                None,
            ));
        };
        let console = console.clone();
        tokio::task::spawn_blocking(move || {
            let mut console = console
                .lock()
                .map_err(|_| ErrorData::internal_error("console lock poisoned", None))?;
            f(&mut console)
        })
        .await
        .map_err(|e| ErrorData::internal_error(e.to_string(), None))?
    }
}
impl ServerHandler for Server {
    fn get_info(&self) -> ServerConfig {
        if matches!(self.target, Target::Attached(_)) {
            return serde_json::from_value(json!({"protocolVersion":"2025-03-26","capabilities":{"tools":{}},"serverInfo":{"name":"tessera-mcp","version":env!("CARGO_PKG_VERSION")},"instructions":"Connected to a running Tessera app. Use commands to discover actions, controls to discover addressable widgets, and screenshot to inspect the current window."})).expect("valid static server config");
        }
        serde_json::from_value(json!({"protocolVersion":"2025-03-26","capabilities":{"tools":{},"resources":{}},"serverInfo":{"name":"tessera-mcp","version":env!("CARGO_PKG_VERSION")},"instructions":"Non-generative photo editing. Recipe mutations accept rationale, group, and expect_recipe; layered-document tools (open_document … list_layers) accept rationale, group, and expect_head, and each edit is one Agent history entry. actions_record/actions_stop/actions_play record and replay tool calls. Export and indexing complete synchronously. See crate README for engine limitations."})).expect("valid static server config")
    }
    fn supported_protocol_versions(&self) -> std::borrow::Cow<'static, [ProtocolVersion]> {
        std::borrow::Cow::Owned(vec![ProtocolVersion::V_2025_03_26])
    }
    async fn list_tools(
        &self,
        _: Option<PaginatedRequestParams>,
        _: RequestContext<RoleServer>,
    ) -> Result<ListToolsResult, ErrorData> {
        let tools = match &self.target {
            Target::Headless(_) => schema::tools(),
            Target::Attached(_) => schema::registry_tools(true),
        };
        model(json!({"tools":tools}))
    }
    async fn call_tool(
        &self,
        request: CallToolRequestParams,
        _: RequestContext<RoleServer>,
    ) -> Result<CallToolResponse, ErrorData> {
        let mut name = request.name.to_string();
        let args = Value::Object(request.arguments.unwrap_or_default());
        let named = name != "command";
        let args = if named {
            args
        } else {
            let invoke: schema::InvokeCommand = arguments(args)?;
            name = invoke.command;
            Value::Object(invoke.params)
        };
        let result = match &self.target {
            Target::Headless(_) if named && name == "commands" => {
                arguments::<schema::NoArguments>(args)?;
                success(text(schema::commands()))
            }
            Target::Headless(_) => {
                self.with_console(move |console| run_command(console, &name, args))
                    .await
            }
            Target::Attached(connection) => {
                if named {
                    if !["commands", "controls", "screenshot"].contains(&name.as_str()) {
                        return Err(ErrorData::invalid_params(
                            format!("unknown attached tool `{name}`; discover IDs with commands"),
                            None,
                        ));
                    }
                    arguments::<schema::NoArguments>(args.clone())?;
                }
                let connection = connection.clone();
                tokio::task::spawn_blocking(move || attached_call(&connection, &name, args))
                    .await
                    .map_err(|e| ErrorData::internal_error(e.to_string(), None))?
            }
        };
        result.map(Into::into)
    }
    async fn list_resources(
        &self,
        _: Option<PaginatedRequestParams>,
        _: RequestContext<RoleServer>,
    ) -> Result<ListResourcesResult, ErrorData> {
        self.with_console(|console| {
            let mut resources=vec![json!({"uri":"tessera://images","name":"Images","mimeType":"application/json"}),json!({"uri":"tessera://albums","name":"Albums","mimeType":"application/json"})];
            for image in console.list_images(None).map_err(resource_error)? {
                let id=image["id"].as_str().ok_or_else(||ErrorData::internal_error("missing catalog ID",None))?;
                for kind in ["render","histogram"] {resources.push(json!({"uri":format!("tessera://images/{id}/{kind}"),"name":format!("{id} {kind}"),"mimeType":"image/png"}));}
            }
            resources.push(json!({"uri":"tessera://people","name":"People","mimeType":"application/json"}));
            let library=library::Library::read(console.app.join("library.json")).map_err(resource_error)?;
            for album in library.albums.values() {resources.push(json!({"uri":format!("tessera://albums/{}",album.id),"name":album.name,"mimeType":"application/json"}));}
            model(json!({"resources":resources}))
        }).await
    }
    async fn read_resource(
        &self,
        request: ReadResourceRequestParams,
        _: RequestContext<RoleServer>,
    ) -> Result<ReadResourceResponse, ErrorData> {
        self.with_console(move |console| read_resource(console, &request.uri))
            .await
            .map(Into::into)
    }
}

pub fn run_command(
    console: &mut Console,
    command: &str,
    params: Value,
) -> Result<CallToolResult, ErrorData> {
    schema::validate(command, &params)
        .map_err(|message| ErrorData::invalid_params(message, None))?;
    dispatch(console, Input::parse(command, params)?)
}

fn attached_call(
    connection: &AppConnection,
    command: &str,
    params: Value,
) -> Result<CallToolResult, ErrorData> {
    let response = connection
        .call(command, params)
        .map_err(|e| ErrorData::internal_error(e.to_string(), None))?;
    match response {
        AppReply::Ok(result) if command == "screenshot" => {
            let data = result["data"]
                .as_str()
                .filter(|data| !data.is_empty() && result["mime_type"] == "image/png")
                .ok_or_else(|| ErrorData::internal_error("invalid screenshot reply", None))?;
            success(json!({"type":"image","data":data,"mimeType":"image/png"}))
        }
        AppReply::Ok(result) => success(text(result)),
        AppReply::Error { code, message } if code == "invalid_params" => {
            Err(ErrorData::invalid_params(message, None))
        }
        AppReply::Error { code, message } => model(json!({
            "isError":true,"content":[text(json!({"error":{"code":code,"message":message}}))]
        })),
    }
}

fn success(content: Value) -> Result<CallToolResult, ErrorData> {
    model(json!({"isError":false,"content":[content]}))
}

enum Input {
    StageChannel(schema::StageChannelRaster),
    Library(Box<LibraryToolRequest>),
    Local(String, Value),
    Engine(Box<ToolRequest>),
    Document(Box<DocumentToolRequest>),
    DescribeDocument(schema::DescribeDocument),
    DocumentPreview(schema::RenderDocumentPreview),
    Record(schema::ActionsRecord),
    Stop(schema::ActionsStop),
    Play(schema::ActionsPlay),
    Open(schema::OpenImage),
    Render(schema::RenderPreview),
    List(schema::ListImages),
    Describe(schema::DescribeImage),
}
impl Input {
    fn parse(name: &str, mut args: Value) -> Result<Self, ErrorData> {
        let name = if name == "remove_object" && args.get("document").is_some() {
            "document_remove_object"
        } else {
            name
        };
        Ok(match name {
            "stage_channel_raster" => Self::StageChannel(arguments(args)?),
            _ if crate::documents::local_tools::NAMES.contains(&name) => {
                Self::Local(name.into(), args)
            }
            "open_image" => Self::Open(arguments(args)?),
            "render_preview" => Self::Render(arguments(args)?),
            "list_images" => Self::List(arguments(args)?),
            "describe_image" => Self::Describe(arguments(args)?),
            "describe_document" => Self::DescribeDocument(arguments(args)?),
            "render_document_preview" => Self::DocumentPreview(arguments(args)?),
            "actions_record" => Self::Record(arguments(args)?),
            "actions_stop" => Self::Stop(arguments(args)?),
            "actions_play" => Self::Play(arguments(args)?),
            _ if LibraryToolCall::NAMES.contains(&name) => {
                args["tool"] = json!(name);
                Self::Library(Box::new(arguments(args)?))
            }
            _ if DocumentToolCall::NAMES.contains(&name) => {
                args["tool"] = json!(name);
                Self::Document(Box::new(arguments(args)?))
            }
            _ => {
                args["tool"] = json!(name);
                Self::Engine(Box::new(arguments(args)?))
            }
        })
    }
}
/// Long edge of the preview attached to document edits (critic loop).
const EDIT_PREVIEW_PX: u32 = 512;

fn dispatch(console: &mut Console, input: Input) -> Result<CallToolResult, ErrorData> {
    let result: Result<Vec<Value>, EngineError> = (|| match input {
        Input::StageChannel(args) => Ok(vec![text(
            json!({"ok":console.documents_mut().stage_document_channel(
            DocumentId(args.document), args.channel.map(engine_api::id::ChannelId)
        )?}),
        )]),
        Input::Library(request) => Ok(vec![text(json!({"ok":console.run_library(*request)?}))]),
        Input::Local(name, args) => Ok(vec![text(
            json!({"ok":crate::documents::local_tools::execute(console, &name, args)?}),
        )]),
        Input::Document(request) => match console.execute_document(*request) {
            DocumentToolResponse::Ok(output) => {
                let mut envelope = json!({"ok":output});
                if let DocumentToolOutput::DocumentOpened { document, .. } = &output {
                    envelope["warnings"] = json!(console.documents().session(*document)?.warnings);
                }
                let mut content = vec![text(envelope)];
                if let DocumentToolOutput::DocumentEdited { document, .. }
                | DocumentToolOutput::DistractionsRemoved { document, .. } = output
                    && let Ok(preview) = console.render_document_preview(document, EDIT_PREVIEW_PX)
                {
                    content.push(rgba_image(&preview)?);
                }
                Ok(content)
            }
            DocumentToolResponse::Error(error) => Err(error),
        },
        Input::DescribeDocument(args) => {
            let d = console.describe_document(
                DocumentId(args.document),
                args.max_px,
                args.thumbnail_px,
            )?;
            let mut summary = d.summary;
            summary["images"] = json!(
                "content[1] is the composite; content[2 + i] is thumbnail i (layers[].thumbnail)"
            );
            let mut content = vec![text(summary), rgba_image(&d.composite)?];
            for t in &d.thumbnails {
                content.push(rgba_image(&t.image)?);
            }
            Ok(content)
        }
        Input::DocumentPreview(args) => Ok(vec![rgba_image(
            &console.render_document_preview(DocumentId(args.document), args.max_px)?,
        )?]),
        Input::Record(args) => {
            console.start_recording(args.name.clone())?;
            Ok(vec![text(json!({ "recording": args.name }))])
        }
        Input::Stop(args) => {
            let action = console.stop_recording()?;
            if let Some(path) = &args.path {
                let path = std::path::Path::new(path);
                if !path.is_absolute()
                    || path.extension().and_then(|e| e.to_str())
                        != Some(crate::actions::ACTION_EXTENSION)
                {
                    return Err(EngineError::invalid(
                        "path",
                        "absolute path ending in .tessera-action required",
                    ));
                }
                action.write(path)?;
            }
            Ok(vec![text(json!({ "action": action, "path": args.path }))])
        }
        Input::Play(args) => {
            let action = match (&args.path, args.action) {
                (Some(path), None) => crate::actions::ActionFile::read(path)?,
                (None, Some(inline)) => crate::actions::ActionFile::from_json(&inline.to_string())?,
                _ => {
                    return Err(EngineError::invalid(
                        "action",
                        "give exactly one of `path` and `action`",
                    ));
                }
            };
            let docs: Vec<DocumentId> = args.documents.iter().copied().map(DocumentId).collect();
            let report = console.play_action(&action, &docs)?;
            if let Some(failure) = &report.failed {
                return Err(EngineError::invalid(
                    "action",
                    format!(
                        "step {} (`{}`) failed: {}; {} earlier step(s) remain applied",
                        failure.step,
                        action.steps[failure.step].action.command,
                        failure.error,
                        report.steps.len()
                    ),
                ));
            }
            Ok(vec![text(json!({ "ok": report }))])
        }
        Input::Open(args) => Ok(vec![text(json!({"image":console.open_image(args.path)?}))]),
        Input::Render(args) => Ok(vec![image(
            &console.render_preview(args.image.parse()?, args.max_px)?,
        )?]),
        Input::List(args) => Ok(vec![text(json!(console.list_images(args.query)?))]),
        Input::Describe(args) => Ok(vec![text(console.describe_image(args.image.parse()?)?)]),
        Input::Engine(request) => {
            if let ToolCall::Compare {
                image_a,
                image_b,
                metric,
            } = request.call
            {
                let compared = console.compare_images(image_a, image_b, metric)?;
                return Ok(vec![
                    image(&compared.images[0])?,
                    image(&compared.images[1])?,
                    text(
                        json!({"metric":metric,"distance":compared.distance,"metrics":compared.metrics}),
                    ),
                ]);
            }
            match console.execute(*request) {
                ToolResponse::Ok(output) => Ok(vec![text(json!({"ok":output}))]),
                ToolResponse::Error(error) => Err(error),
            }
        }
    })();
    match result {
        Ok(content) => model(json!({"content":content,"isError":false})),
        Err(error) => model(json!({"content":[text(json!({"error":error}))],"isError":true})),
    }
}
fn text(value: Value) -> Value {
    json!({"type":"text","text":value.to_string()})
}
fn image(rgb: &image::RgbImage) -> Result<Value, EngineError> {
    Ok(json!({"type":"image","data":png(rgb)?,"mimeType":"image/png"}))
}
fn rgba_image(rgba: &image::RgbaImage) -> Result<Value, EngineError> {
    Ok(
        json!({"type":"image","data":encode_png(image::DynamicImage::ImageRgba8(rgba.clone()))?,"mimeType":"image/png"}),
    )
}
fn png(rgb: &image::RgbImage) -> Result<String, EngineError> {
    encode_png(image::DynamicImage::ImageRgb8(rgb.clone()))
}
fn encode_png(image: image::DynamicImage) -> Result<String, EngineError> {
    let mut bytes = std::io::Cursor::new(Vec::new());
    image
        .write_to(&mut bytes, image::ImageFormat::Png)
        .map_err(|e| EngineError::Encode {
            format: "png".into(),
            message: e.to_string(),
        })?;
    Ok(base64::engine::general_purpose::STANDARD.encode(bytes.into_inner()))
}
fn arguments<T: DeserializeOwned>(value: Value) -> Result<T, ErrorData> {
    serde_json::from_value(value).map_err(|e| ErrorData::invalid_params(e.to_string(), None))
}
fn model<T: DeserializeOwned>(value: Value) -> Result<T, ErrorData> {
    serde_json::from_value(value).map_err(|e| ErrorData::internal_error(e.to_string(), None))
}
fn resource_error(error: EngineError) -> ErrorData {
    ErrorData::invalid_params(error.to_string(), Some(json!(error)))
}
fn read_resource(console: &Console, uri: &str) -> Result<ReadResourceResult, ErrorData> {
    let data = match uri {
        "tessera://people" => Some(json!(console.people().map_err(resource_error)?)),
        "tessera://images" => Some(json!(console.list_images(None).map_err(resource_error)?)),
        "tessera://albums" => Some(json!(
            library::Library::read(console.app.join("library.json"))
                .map_err(resource_error)?
                .albums
        )),
        _ => None,
    };
    if let Some(data) = data {
        return model(
            json!({"contents":[{"uri":uri,"mimeType":"application/json","text":data.to_string()}]}),
        );
    }
    if let Some(id) = uri.strip_prefix("tessera://albums/") {
        let id: i64 = id
            .parse()
            .map_err(|_| ErrorData::invalid_params("invalid album ID", None))?;
        let library =
            library::Library::read(console.app.join("library.json")).map_err(resource_error)?;
        let album = library
            .albums
            .values()
            .find(|a| a.id == id)
            .ok_or_else(|| ErrorData::invalid_params("album not found", None))?;
        return model(
            json!({"contents":[{"uri":uri,"mimeType":"application/json","text":serde_json::to_string(album).map_err(|e|ErrorData::internal_error(e.to_string(),None))?}]}),
        );
    }
    let (id, kind) = uri
        .strip_prefix("tessera://images/")
        .and_then(|s| s.split_once('/'))
        .ok_or_else(|| ErrorData::invalid_params("unknown resource URI", None))?;
    if !matches!(kind, "render" | "histogram") {
        return Err(ErrorData::invalid_params("unknown image resource", None));
    }
    let preview = console
        .render_preview(id.parse().map_err(resource_error)?, 1024)
        .map_err(resource_error)?;
    let rgb = if kind == "histogram" {
        histogram_image(&preview).map_err(resource_error)?
    } else {
        preview
    };
    model(
        json!({"contents":[{"uri":uri,"mimeType":"image/png","blob":png(&rgb).map_err(resource_error)?}]}),
    )
}
fn histogram_image(rgb: &image::RgbImage) -> Result<image::RgbImage, EngineError> {
    let h = crate::pixels::histogram(rgb, 256)?;
    let mut chart = image::RgbImage::from_pixel(256, 128, image::Rgb([16; 3]));
    let max = h
        .red
        .iter()
        .chain(&h.green)
        .chain(&h.blue)
        .copied()
        .max()
        .unwrap_or(1)
        .max(1);
    for (channel, bins) in [&h.red, &h.green, &h.blue].iter().enumerate() {
        for (x, count) in bins.iter().enumerate() {
            let height = (u64::from(*count) * 127 / u64::from(max)) as u32;
            for y in 128 - height..128 {
                chart.get_pixel_mut(x as u32, y)[channel] = 255;
            }
        }
    }
    Ok(chart)
}

#[cfg(test)]
mod people_tests {
    use super::*;
    #[test]
    fn remove_object_document_alias_has_union_schema_and_canonical_dispatch() {
        let recipe = json!({"image":"1".repeat(32),"mask":1});
        let document = json!({"document":1,"layer":2,"params":{"mask":[]},"expect_head":null});
        schema::validate("remove_object", &recipe).unwrap();
        schema::validate("remove_object", &document).unwrap();
        assert!(matches!(
            Input::parse("remove_object", recipe).unwrap(),
            Input::Engine(_)
        ));
        let Input::Document(req) = Input::parse("remove_object", document).unwrap() else {
            panic!("recipe dispatch")
        };
        assert_eq!(req.call.name(), "document_remove_object");
        assert_eq!(req.expect_head, Some(None));
        let tool = schema::tools()
            .into_iter()
            .find(|v| v["name"] == "remove_object")
            .unwrap();
        assert_eq!(tool["inputSchema"]["oneOf"].as_array().unwrap().len(), 2);
    }

    #[test]
    fn library_request_dispatches_to_catalog_and_reports_missing_person() {
        let dir = tempfile::tempdir().unwrap();
        let mut console = Console::open(dir.path()).unwrap();
        console.index.create_person("1", None, None).unwrap();
        let args = json!({"person_id":1,"name":"Ada"});
        schema::validate("name_person", &args).unwrap();
        let result = dispatch(&mut console, Input::parse("name_person", args).unwrap()).unwrap();
        assert_eq!(result.is_error, Some(false));
        assert_eq!(
            console.index.people().unwrap()[0].name.as_deref(),
            Some("Ada")
        );
        let result = dispatch(
            &mut console,
            Input::parse("name_person", json!({"person_id":99,"name":"Missing"})).unwrap(),
        )
        .unwrap();
        assert_eq!(result.is_error, Some(true));
        assert_eq!(
            console.index.people().unwrap()[0].name.as_deref(),
            Some("Ada")
        );
    }
}
