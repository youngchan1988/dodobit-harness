//! Attachment store, ported from
//! `sdk/typescript-backend/src/attachments.ts`: content-addressed, immutable
//! objects under `<dataDir>/attachments/v1`.
//!
//! Images land in `objects/<sha[:2]>/<sha>` keyed by exact bytes; files in
//! `files/<sha[:2]>/<sha>/<leaf-name>` so the model's read tool can open the
//! real file name. `attachmentId` is always `sha256:<hex>`.

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use base64::Engine as _;
use serde_json::{json, Value};

use super::util::sha256_hex;
use crate::types::AttachmentRef;

const MAX_IMAGE_BYTES: usize = 50 * 1024 * 1024;
const MAX_FILE_BYTES: usize = 200 * 1024 * 1024;
static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

fn root(data_dir: &Path) -> PathBuf {
    data_dir.join("attachments").join("v1")
}

pub(crate) fn sniff_image_media_type(buffer: &[u8]) -> Option<&'static str> {
    if buffer.len() >= 8 && buffer[..8] == [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a] {
        return Some("image/png");
    }
    if buffer.len() >= 6 && (&buffer[..6] == b"GIF87a" || &buffer[..6] == b"GIF89a") {
        return Some("image/gif");
    }
    if buffer.len() >= 3 && buffer[0] == 0xff && buffer[1] == 0xd8 && buffer[2] == 0xff {
        return Some("image/jpeg");
    }
    if buffer.len() >= 12 && &buffer[..4] == b"RIFF" && &buffer[8..12] == b"WEBP" {
        return Some("image/webp");
    }
    None
}

fn be_u32(buffer: &[u8], offset: usize) -> Option<u32> {
    let slice = buffer.get(offset..offset + 4)?;
    Some(u32::from_be_bytes([slice[0], slice[1], slice[2], slice[3]]))
}

fn le_u16(buffer: &[u8], offset: usize) -> Option<u16> {
    let slice = buffer.get(offset..offset + 2)?;
    Some(u16::from_le_bytes([slice[0], slice[1]]))
}

fn be_u16(buffer: &[u8], offset: usize) -> Option<u16> {
    let slice = buffer.get(offset..offset + 2)?;
    Some(u16::from_be_bytes([slice[0], slice[1]]))
}

/// Best-effort intrinsic dimensions from the encoded header.
pub(crate) fn sniff_image_dimensions(buffer: &[u8], media_type: &str) -> Option<(u64, u64)> {
    match media_type {
        "image/png" if buffer.len() >= 24 && &buffer[12..16] == b"IHDR" => {
            Some((be_u32(buffer, 16)? as u64, be_u32(buffer, 20)? as u64))
        }
        "image/gif" if buffer.len() >= 10 => {
            Some((le_u16(buffer, 6)? as u64, le_u16(buffer, 8)? as u64))
        }
        "image/webp" if buffer.len() >= 30 => {
            let format = &buffer[12..16];
            if format == b"VP8X" {
                let width = 1 + (buffer[24] as u64 | (buffer[25] as u64) << 8 | (buffer[26] as u64) << 16);
                let height = 1 + (buffer[27] as u64 | (buffer[28] as u64) << 8 | (buffer[29] as u64) << 16);
                Some((width, height))
            } else if format == b"VP8 " {
                Some((
                    (le_u16(buffer, 26)? & 0x3fff) as u64,
                    (le_u16(buffer, 28)? & 0x3fff) as u64,
                ))
            } else {
                None
            }
        }
        "image/jpeg" => {
            let mut offset = 2usize;
            while offset + 9 < buffer.len() {
                if buffer[offset] != 0xff {
                    break;
                }
                let marker = buffer[offset + 1];
                let length = be_u16(buffer, offset + 2)? as usize;
                if (0xc0..=0xcf).contains(&marker)
                    && marker != 0xc4
                    && marker != 0xc8
                    && marker != 0xcc
                {
                    return Some((
                        be_u16(buffer, offset + 7)? as u64,
                        be_u16(buffer, offset + 5)? as u64,
                    ));
                }
                offset += 2 + length;
            }
            None
        }
        _ => None,
    }
}

/// Strips directories/control characters; keeps a readable leaf name.
pub(crate) fn file_leaf_name(name: &str) -> String {
    let base = name
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or("file");
    let cleaned: String = base
        .chars()
        .filter(|ch| !ch.is_control())
        .collect::<String>()
        .trim()
        .to_string();
    if cleaned.is_empty() {
        "file".to_string()
    } else {
        cleaned.chars().take(180).collect()
    }
}

fn write_atomic(target: &Path, buffer: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    if let Some(parent) = target.parent() {
        fs::create_dir_all(parent)?;
    }
    let seq = TMP_SEQ.fetch_add(1, Ordering::SeqCst);
    let tmp = target
        .parent()
        .unwrap_or_else(|| Path::new("."))
        .join(format!(".tmp-{}-{seq}", std::process::id()));
    {
        let mut file = fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o400)
            .open(&tmp)?;
        file.write_all(buffer)?;
    }
    fs::rename(&tmp, target)
}

pub(crate) fn store_image(
    data_dir: &Path,
    buffer: &[u8],
    name: Option<&str>,
    media_type: Option<&str>,
) -> Result<AttachmentRef, String> {
    if buffer.is_empty() {
        return Err("image is empty".to_string());
    }
    if buffer.len() > MAX_IMAGE_BYTES {
        return Err(format!("image exceeds {MAX_IMAGE_BYTES} bytes"));
    }
    let media_type = media_type
        .map(str::to_string)
        .or_else(|| sniff_image_media_type(buffer).map(str::to_string))
        .ok_or_else(|| "unsupported image media type".to_string())?;
    let (width, height) = sniff_image_dimensions(buffer, &media_type)
        .filter(|(width, height)| *width > 0 && *height > 0)
        .ok_or_else(|| format!("cannot read image dimensions for {media_type}"))?;
    let digest = sha256_hex(buffer);
    write_atomic(&root(data_dir).join("objects").join(&digest[..2]).join(&digest), buffer)
        .map_err(|error| error.to_string())?;
    Ok(AttachmentRef {
        attachment_id: format!("sha256:{digest}"),
        media_type: Some(media_type),
        bytes: buffer.len() as u64,
        width: Some(width),
        height: Some(height),
        name: name.map(str::to_string),
        extra: Default::default(),
    })
}

pub(crate) fn store_file(
    data_dir: &Path,
    buffer: &[u8],
    name: &str,
) -> Result<(AttachmentRef, PathBuf), String> {
    if buffer.len() > MAX_FILE_BYTES {
        return Err(format!("file exceeds {MAX_FILE_BYTES} bytes"));
    }
    let leaf = file_leaf_name(name);
    let digest = sha256_hex(buffer);
    let file_path = root(data_dir)
        .join("files")
        .join(&digest[..2])
        .join(&digest)
        .join(&leaf);
    write_atomic(&file_path, buffer).map_err(|error| error.to_string())?;
    Ok((
        AttachmentRef {
            attachment_id: format!("sha256:{digest}"),
            media_type: None,
            bytes: buffer.len() as u64,
            width: None,
            height: None,
            name: Some(leaf),
            extra: Default::default(),
        },
        file_path,
    ))
}

fn digest_of(attachment_id: &str) -> Option<&str> {
    let digest = attachment_id.strip_prefix("sha256:")?;
    if digest.len() == 64 && digest.chars().all(|ch| ch.is_ascii_hexdigit() && !ch.is_ascii_uppercase()) {
        Some(digest)
    } else {
        None
    }
}

pub(crate) fn attachment_path(
    data_dir: &Path,
    attachment_id: &str,
    name: Option<&str>,
) -> Option<PathBuf> {
    let digest = digest_of(attachment_id)?;
    match name {
        Some(name) => Some(
            root(data_dir)
                .join("files")
                .join(&digest[..2])
                .join(digest)
                .join(file_leaf_name(name)),
        ),
        None => Some(root(data_dir).join("objects").join(&digest[..2]).join(digest)),
    }
}

/// Locate stored bytes for reading back: images at `objects/<sha>`; files at
/// `files/<sha>/<leaf>`, by leaf name or, when exactly one leaf exists, by
/// digest directory.
pub(crate) fn resolve_attachment_path(
    data_dir: &Path,
    attachment_id: &str,
    name: Option<&str>,
) -> Option<PathBuf> {
    let objects = attachment_path(data_dir, attachment_id, None)?;
    if objects.exists() {
        return Some(objects);
    }
    if let Some(named) = attachment_path(data_dir, attachment_id, name) {
        if named.exists() {
            return Some(named);
        }
    }
    let digest = digest_of(attachment_id)?;
    let dir = root(data_dir).join("files").join(&digest[..2]).join(digest);
    let mut leaves: Vec<PathBuf> = fs::read_dir(dir)
        .ok()?
        .flatten()
        .map(|entry| entry.path())
        .collect();
    if leaves.len() == 1 {
        leaves.pop()
    } else {
        None
    }
}

/// Resolves a durable ref against the store: images gain a data URL, files the
/// read-only path their handle text advertises.
pub(crate) fn resolve_for_request(data_dir: &Path, reference: &AttachmentRef) -> Option<Value> {
    let mut value = serde_json::to_value(reference).ok()?;
    let object = value.as_object_mut()?;
    if reference.media_type.is_some() {
        let path = attachment_path(data_dir, &reference.attachment_id, None)?;
        let bytes = fs::read(path).ok()?;
        let encoded = base64::engine::general_purpose::STANDARD.encode(bytes);
        let media_type = reference.media_type.clone().unwrap_or_default();
        object.insert(
            "dataUrl".to_string(),
            json!(format!("data:{media_type};base64,{encoded}")),
        );
    } else {
        let path = attachment_path(
            data_dir,
            &reference.attachment_id,
            reference.name.as_deref(),
        )?;
        if !path.exists() {
            return None;
        }
        object.insert("path".to_string(), json!(path.display().to_string()));
    }
    Some(value)
}

/// Resolves durable attachment refs inside a provider request before dispatch:
/// images gain `dataUrl` (or `offloaded`), files `handleText`.
pub(crate) fn resolve_request_attachments(request_json: &str, data_dir: &Path) -> String {
    let Ok(mut parsed) = serde_json::from_str::<Value>(request_json) else {
        return request_json.to_string();
    };
    let Some(messages) = parsed.get_mut("messages").and_then(Value::as_array_mut) else {
        return request_json.to_string();
    };
    for message in messages {
        let Some(blocks) = message.get_mut("content").and_then(Value::as_array_mut) else {
            continue;
        };
        for block in blocks {
            let kind = block.get("type").and_then(Value::as_str).unwrap_or("");
            let reference = block
                .get("attachment")
                .and_then(|value| serde_json::from_value::<AttachmentRef>(value.clone()).ok());
            let Some(reference) = reference else { continue };
            match kind {
                "image" => {
                    if let Some(resolved) = resolve_for_request(data_dir, &reference) {
                        if let Some(data_url) = resolved.get("dataUrl") {
                            block["dataUrl"] = data_url.clone();
                        }
                    } else {
                        block["offloaded"] = json!(true);
                    }
                }
                "file" => {
                    let handle = match resolve_for_request(data_dir, &reference) {
                        Some(resolved) => format!(
                            "[File \"{}\" ({} bytes, {}): verbatim read-only copy saved at \"{}\". Read that path with your file tools when its contents are needed.]",
                            reference.name.as_deref().unwrap_or("file"),
                            reference.bytes,
                            reference.attachment_id,
                            resolved.get("path").and_then(Value::as_str).unwrap_or("")
                        ),
                        None => format!(
                            "[File \"{}\": unavailable]",
                            reference.name.as_deref().unwrap_or("file")
                        ),
                    };
                    block["handleText"] = json!(handle);
                }
                _ => {}
            }
        }
    }
    parsed.to_string()
}
