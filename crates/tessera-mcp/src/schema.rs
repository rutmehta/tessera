//! Every engine input schema is derived from its serde source at build time.
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
#[allow(dead_code)]
mod wire {
    include!(concat!(env!("OUT_DIR"), "/wire_schemas.rs"));
}

#[derive(Deserialize, Serialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct OpenImage {
    pub path: String,
}
#[derive(Deserialize, Serialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct RenderPreview {
    pub image: String,
    #[serde(default = "default_max")]
    pub max_px: u32,
}
fn default_max() -> u32 {
    1024
}
#[derive(Deserialize, Serialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct ListImages {
    #[serde(default)]
    pub query: Option<String>,
}
#[derive(Deserialize, Serialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct DescribeImage {
    pub image: String,
}

/// `describe_document`: layers, sizes, blend modes, history, selection,
/// a composite preview and layer thumbnails.
#[derive(Deserialize, Serialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct DescribeDocument {
    /// Document.
    pub document: u64,
    /// Long edge of the composite preview (1..=8192, never upscaled).
    #[serde(default = "default_describe")]
    pub max_px: u32,
    /// Long edge of layer thumbnails (1..=1024); `null` = no thumbnails.
    #[serde(default = "default_thumb")]
    pub thumbnail_px: Option<u32>,
}
fn default_describe() -> u32 {
    512
}
fn default_thumb() -> Option<u32> {
    Some(96)
}
/// `render_document_preview`: the composite through the GPU-resident renderer.
#[derive(Deserialize, Serialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct RenderDocumentPreview {
    /// Document.
    pub document: u64,
    /// Long edge (1..=8192, never upscaled).
    #[serde(default = "default_max")]
    pub max_px: u32,
}
/// `actions_record`: start recording executed tool calls as an Action.
#[derive(Deserialize, Serialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct ActionsRecord {
    /// Action name.
    pub name: String,
}
/// `actions_stop`: stop recording; returns the action and optionally
/// writes it as a `.tessera-action` file.
#[derive(Deserialize, Serialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct ActionsStop {
    /// Absolute output path ending in `.tessera-action`.
    #[serde(default)]
    pub path: Option<String>,
}
/// `actions_play`: replay an action on open documents (one per input).
#[derive(Deserialize, Serialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct ActionsPlay {
    /// Absolute path of a `.tessera-action` file (or give `action`).
    #[serde(default)]
    pub path: Option<String>,
    /// Inline action object (the file's JSON).
    #[serde(default)]
    pub action: Option<Value>,
    /// Documents bound to the action's inputs, in order.
    #[serde(default)]
    pub documents: Vec<u64>,
}

/// Stage a snapshot of the active selection or a named channel for channel edits.
#[derive(Deserialize, Serialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct StageChannelRaster {
    pub document: u64,
    /// Absent = active selection; otherwise a persistent alpha or spot channel.
    #[serde(default)]
    pub channel: Option<u64>,
}

/// Extra (non-engine) tools, in list order.
pub(crate) const EXTRA: [&str; 10] = [
    "open_image",
    "render_preview",
    "list_images",
    "describe_image",
    "describe_document",
    "render_document_preview",
    "actions_record",
    "actions_stop",
    "actions_play",
    "stage_channel_raster",
];

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct InvokeCommand {
    pub command: String,
    #[serde(default)]
    pub params: serde_json::Map<String, Value>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
pub(crate) struct NoArguments {}

pub fn tools() -> Vec<Value> {
    let mut tools = command_tools();
    tools.extend(registry_tools(false));
    tools
}

pub fn commands() -> Value {
    json!({"commands":command_tools().into_iter().map(|tool| json!({
        "id":tool["name"],
        "description":tool["description"],
        "inputSchema":tool["inputSchema"]
    })).collect::<Vec<_>>()})
}

pub(crate) fn registry_tools(attached: bool) -> Vec<Value> {
    let empty = schemars::schema_for!(NoArguments);
    let mut tools = vec![
        json!({"name":"commands","description":"Discover commands and their JSON parameter schemas for the current target.","inputSchema":empty}),
        json!({"name":"command","description":"Run a command by stable ID. Use commands to discover the supported IDs and parameters.","inputSchema":schemars::schema_for!(InvokeCommand)}),
    ];
    if attached {
        tools.extend([
            json!({"name":"controls","description":"List addressable controls in the active Tessera window.","inputSchema":empty}),
            json!({"name":"screenshot","description":"Capture the current Tessera window as a PNG image.","inputSchema":empty}),
        ]);
    }
    tools
}

fn command_tools() -> Vec<Value> {
    let mut schemas = wire::engine_schemas();
    schemas.extend(wire::document_schemas());
    schemas.extend(wire::library_schemas());
    schemas.extend([
        serde_json::to_value(schemars::schema_for!(OpenImage)).unwrap(),
        serde_json::to_value(schemars::schema_for!(RenderPreview)).unwrap(),
        serde_json::to_value(schemars::schema_for!(ListImages)).unwrap(),
        serde_json::to_value(schemars::schema_for!(DescribeImage)).unwrap(),
        serde_json::to_value(schemars::schema_for!(DescribeDocument)).unwrap(),
        serde_json::to_value(schemars::schema_for!(RenderDocumentPreview)).unwrap(),
        serde_json::to_value(schemars::schema_for!(ActionsRecord)).unwrap(),
        serde_json::to_value(schemars::schema_for!(ActionsStop)).unwrap(),
        serde_json::to_value(schemars::schema_for!(ActionsPlay)).unwrap(),
        serde_json::to_value(schemars::schema_for!(StageChannelRaster)).unwrap(),
    ]);
    schemas.extend(crate::documents::local_tools::schemas());
    engine_api::tools::ToolCall::NAMES
        .into_iter()
        .chain(engine_api::tools::DocumentToolCall::NAMES)
        .chain(engine_api::tools::LibraryToolCall::NAMES)
        .chain(EXTRA)
        .chain(crate::documents::local_tools::NAMES)
        .zip(schemas)
        .map(|(name, mut schema)| {
            if name == "remove_object" {
                let mut document =
                    serde_json::to_value(schemars::schema_for!(wire::DocumentRemoveObject))
                        .unwrap();
                let mut defs = schema
                    .as_object_mut()
                    .unwrap()
                    .remove("$defs")
                    .unwrap_or_else(|| json!({}));
                if let Some(extra) = document.as_object_mut().unwrap().remove("$defs") {
                    defs.as_object_mut()
                        .unwrap()
                        .extend(extra.as_object().unwrap().clone());
                }
                schema = json!({"type":"object", "oneOf":[schema,document], "$defs":defs});
            }
            json!({"name":name,"description":description(name),"inputSchema":schema})
        })
        .collect()
}
fn description(name: &str) -> &str {
    match name {
        "stage_channel_raster" => {
            "Stage an immutable snapshot of an active selection or channel; returns the raster reference for add_channel/edit_channel. No history edit."
        }
        "assign_person" => {
            "Assign current faces to an existing numeric catalog identity; validates every reference first. Catalog-only by default."
        }
        "confirm_person" => {
            "Confirm/unconfirm faces only if every assignment matches the expected identity. Metadata writes are opt-in."
        }
        "merge_people" => {
            "Merge source into target, retaining target ID/name and confirmation flags. Metadata writes are opt-in."
        }
        "split_person" => {
            "Split current members into a new unnamed numeric identity; moved confirmations reset. Metadata writes are opt-in."
        }
        "name_person" => {
            "Name or explicitly clear a numeric catalog identity. Catalog keywords and sidecar writes are independently opt-in; XMP keywords require both."
        }
        "remove_object" => {
            "Recipe calls retain their existing behavior. With document, layer and params, aliases document_remove_object: local non-generative removal, no implicit model downloads."
        }
        "retouch_skin" => "Unsupported until a non-generative skin retouch backend exists.",
        "apply_style" => {
            "Apply preset JSON resolved by StyleId in app-dir/styles/index.json; one Agent history entry."
        }
        "compare" => {
            "Both current renders plus mean, contrast, clipping and the requested comparison distance."
        }
        "open_image" => {
            "Resolve an image file by indexing its parent directory. Returns its stable catalog ID."
        }
        "render_preview" => {
            "Render current recipe as an image, bounded by max_px (1..4096), without upscaling."
        }
        "describe_image" => {
            "Metadata, stored faces and deterministic quality measurements; caption remains an explicit placeholder."
        }
        "open_document" => {
            "Open a .tessera-doc, PSD/PSB, JPEG or PNG as a layered document. Returns its session id."
        }
        "add_layer" => {
            "Add a pixel layer, group or solid-colour fill layer. One Agent history entry."
        }
        "add_text" => {
            "Add editable text with styled runs, paragraph layout and a canvas transform. One Agent history entry."
        }
        "edit_text" => "Replace an editable text model and transform. One Agent history entry.",
        "edit_text_runs" => {
            "Replace a half-open range of text run indexes, retaining paragraph layout and transform. One Agent history entry."
        }
        "add_shape" => {
            "Add an editable vector path with fill, stroke and optional live shape parameters. One Agent history entry."
        }
        "edit_shape" => "Replace an editable vector model and transform. One Agent history entry.",
        "set_vector_mask" => {
            "Set a document-space vector mask with enable, feather and density controls. One Agent history entry."
        }
        "remove_vector_mask" => "Remove a layer's vector mask. One Agent history entry.",
        "convert_to_pixels" => {
            "Rasterize editable text or shape content, retaining layer properties and masks. One Agent history entry."
        }
        "set_layer_props" => {
            "Change name, visibility, opacity, fill, blend mode, clipping or colour tag. One Agent history entry."
        }
        "paint_stroke" => {
            "Paint or erase one brush stroke (points + brush parameters, never pixels) on a layer or its mask, limited by the selection. One Agent history entry."
        }
        "set_pixel_selection" => {
            "Replace/add/subtract/intersect the pixel selection with a marquee, ellipse, polygon, layer transparency or saved selection; optional feather and save_as. One Agent history entry."
        }
        "apply_adjustment_layer" => {
            "Add a non-destructive adjustment layer (levels, curves, hue/saturation, exposure, invert, posterize, threshold, channel mixer), masked by the selection by default. One Agent history entry."
        }
        "transform_layer" => {
            "Affine-transform a pixel layer (resampled), smart object, editable text or vector shape (placement). One Agent history entry."
        }
        "merge_down" => "Merge a layer into the pixel layer below it. One Agent history entry.",
        "export_document" => {
            "Write the document as .tessera-doc, PSD/PSB or a flattened JPEG/PNG/TIFF. Completes before returning."
        }
        "list_layers" => "The layer tree, bottom to top, every group before its children.",
        "describe_document" => {
            "Layers (kinds, sizes, blend modes), history with rationales, selection, a composite preview and layer thumbnails."
        }
        "render_document_preview" => {
            "The document composite rendered by the GPU-resident compositor at the pyramid level fitting max_px."
        }
        "actions_record" => "Start recording executed tool calls as an Action (spec 02 §11).",
        "actions_stop" => {
            "Stop recording; returns the .tessera-action JSON and optionally writes it."
        }
        "actions_play" => {
            "Replay a recorded Action on open documents (one per input); each step is an Agent history entry."
        }
        _ => name,
    }
}

/// Rejects argument keys the derived schema does not name (including keys of
/// flattened members, which serde cannot deny).
fn known_keys(schema: &Value, input: &Value) -> Result<(), String> {
    fn collect<'a>(node: &'a Value, root: &'a Value, out: &mut Vec<&'a str>, depth: usize) {
        if depth > 8 {
            return;
        }
        if let Some(r) = node.get("$ref").and_then(Value::as_str)
            && let Some(name) = r.strip_prefix("#/$defs/")
            && let Some(def) = root.get("$defs").and_then(|d| d.get(name))
        {
            collect(def, root, out, depth + 1);
        }
        if let Some(props) = node.get("properties").and_then(Value::as_object) {
            out.extend(props.keys().map(String::as_str));
        }
        for key in ["allOf", "anyOf", "oneOf"] {
            for sub in node
                .get(key)
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
            {
                collect(sub, root, out, depth + 1);
            }
        }
    }
    let mut keys = Vec::new();
    collect(schema, schema, &mut keys, 0);
    for key in input.as_object().into_iter().flat_map(|o| o.keys()) {
        if !keys.contains(&key.as_str()) {
            return Err(format!("unknown field `{key}`"));
        }
    }
    Ok(())
}

/// Validate with the same serde declarations used by the schema derives, then
/// let the original engine deserializer validate custom IDs and invariants.
pub(crate) fn validate(name: &str, input: &Value) -> Result<(), String> {
    if !input.is_object() {
        return Err("command parameters must be a JSON object".into());
    }
    if let Some(index) = engine_api::tools::LibraryToolCall::NAMES
        .iter()
        .position(|n| *n == name)
    {
        wire::validate_library(index, input.clone()).map_err(|e| e.to_string())?;
        // The engine's nested contracts intentionally accept unknown members;
        // the MCP boundary must not silently accept misspelled write opt-ins.
        if let Some(writes) = input.get("writes").and_then(Value::as_object) {
            for key in writes.keys() {
                if !["write_sidecars", "person_keywords"].contains(&key.as_str()) {
                    return Err(format!("unknown writes field `{key}`"));
                }
            }
        }
        if let Some(faces) = input.get("faces").and_then(Value::as_array) {
            for face in faces {
                for key in face.as_object().into_iter().flat_map(|f| f.keys()) {
                    if !["image_id", "ordinal"].contains(&key.as_str()) {
                        return Err(format!("unknown face field `{key}`"));
                    }
                }
            }
        }
        return known_keys(&wire::library_schemas()[index], input);
    }
    if crate::documents::local_tools::NAMES.contains(&name) {
        return crate::documents::local_tools::validate(name, input);
    }
    let name = if name == "remove_object" && input.get("document").is_some() {
        "document_remove_object"
    } else {
        name
    };
    if let Some(index) = engine_api::tools::ToolCall::NAMES
        .iter()
        .position(|n| *n == name)
    {
        return wire::validate_engine(index, input.clone()).map_err(|e| e.to_string());
    }
    if let Some(index) = engine_api::tools::DocumentToolCall::NAMES
        .iter()
        .position(|n| *n == name)
    {
        wire::validate_document(index, input.clone()).map_err(|e| e.to_string())?;
        return known_keys(&wire::document_schemas()[index], input);
    }
    fn parse<T: serde::de::DeserializeOwned>(value: &Value) -> Result<(), String> {
        serde_json::from_value::<T>(value.clone())
            .map(|_| ())
            .map_err(|e| e.to_string())
    }
    match name {
        "stage_channel_raster" => parse::<StageChannelRaster>(input),
        "open_image" => parse::<OpenImage>(input),
        "render_preview" => parse::<RenderPreview>(input),
        "list_images" => parse::<ListImages>(input),
        "describe_image" => parse::<DescribeImage>(input),
        "describe_document" => parse::<DescribeDocument>(input),
        "render_document_preview" => parse::<RenderDocumentPreview>(input),
        "actions_record" => parse::<ActionsRecord>(input),
        "actions_stop" => parse::<ActionsStop>(input),
        "actions_play" => parse::<ActionsPlay>(input),
        _ => Err(format!("unknown tool: {name}")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn editable_model_schemas_and_validation_are_typed() {
        let index = engine_api::tools::DocumentToolCall::NAMES
            .iter()
            .position(|n| *n == "add_text")
            .unwrap();
        let schema = &wire::document_schemas()[index];
        assert!(schema["$defs"]["TextModel"]["properties"]["runs"].is_object());
        assert!(schema["$defs"]["TextRun"]["properties"]["family"].is_object());
        let args = json!({"document":1,"model":{"runs":[{"text":"Hello","size":24}]}});
        validate("add_text", &args).unwrap();
        assert!(
            validate(
                "add_text",
                &json!({"document":1,"model":{"runs":[{"text":"Hi","szie":24}]}})
            )
            .is_err()
        );
        assert!(
            validate(
                "edit_text_runs",
                &json!({"document":1,"layer":2,"range":{"start":0,"end":1},"runs":[]})
            )
            .is_ok()
        );
        let index = engine_api::tools::DocumentToolCall::NAMES
            .iter()
            .position(|n| *n == "add_shape")
            .unwrap();
        let schema = &wire::document_schemas()[index];
        assert!(schema["$defs"]["ShapeModel"]["properties"]["path"].is_object());
        assert!(schema["$defs"]["Stroke"]["properties"]["dashes"].is_object());
    }

    #[test]
    fn people_wire_requires_explicit_name_and_confirmation() {
        assert!(validate("name_person", &json!({"person_id":1,"name":null})).is_ok());
        assert!(validate("name_person", &json!({"person_id":1})).is_err());
        assert!(validate("confirm_person", &json!({"person_id":1,"faces":[]})).is_err());
        assert!(
            validate(
                "name_person",
                &json!({"person_id":1,"name":"Ada","typo":true})
            )
            .is_err()
        );
        assert!(
            validate(
                "name_person",
                &json!({"person_id":1,"name":"Ada","writes":{"write_sidecar":true}})
            )
            .is_err()
        );
    }

    #[test]
    fn document_wire_types_accept_envelope_flatten_and_reject_typos() {
        let ok = [
            (
                "set_layer_props",
                json!({"document":1,"layer":2,"opacity":0.5,"rationale":"r","expect_head":null}),
            ),
            (
                "set_pixel_selection",
                json!({"document":1,"shape":"rect","rect":{"x0":0,"y0":0,"x1":4,"y1":4},"mode":"add","expect_head":3}),
            ),
            (
                "paint_stroke",
                json!({"document":1,"layer":2,"points":[{"x":1.0,"y":2.0}],"brush":{"size":5.0}}),
            ),
            (
                "apply_adjustment_layer",
                json!({"document":1,"adjustment":{"kind":"invert"}}),
            ),
            (
                "transform_layer",
                json!({"document":1,"layer":2,"transform":[1.0,0.0,3.0,0.0,1.0,4.0]}),
            ),
            (
                "export_document",
                json!({"document":1,"settings":{"path":"/tmp/x.png","format":{"container":"image","encoding":{"format":"png","bit_depth":8}}}}),
            ),
        ];
        for (name, args) in ok {
            validate(name, &args).unwrap_or_else(|e| panic!("{name}: {e}"));
            let mut tagged = args.clone();
            tagged["tool"] = json!(name);
            serde_json::from_value::<engine_api::tools::DocumentToolRequest>(tagged).unwrap();
        }
        let bad = [
            (
                "set_layer_props",
                json!({"document":1,"layer":2,"opacty":0.5}),
            ),
            (
                "set_pixel_selection",
                json!({"document":1,"shape":"rect","rect":{"x0":0,"y0":0,"x1":4,"y1":4},"moed":"add"}),
            ),
            (
                "add_layer",
                json!({"document":1,"layer":{"kind":"pixel"},"typo":1}),
            ),
            ("paint_stroke", json!({"document":1,"layer":2})),
            ("merge_down", json!({"document":"one","layer":2})),
        ];
        for (name, args) in bad {
            assert!(validate(name, &args).is_err(), "{name} accepted {args}");
        }
    }

    #[test]
    fn derived_flattened_wire_type_accepts_envelope_and_rejects_unknown_fields() {
        let args = json!({"image":"1".repeat(32),"exposure":0.5,"rationale":"lift","group":4});
        assert!(serde_json::from_value::<wire::SetTone>(args.clone()).is_ok());
        let mut bad = args;
        bad["exposuer"] = json!(1);
        assert!(serde_json::from_value::<wire::SetTone>(bad).is_err());
    }
}
