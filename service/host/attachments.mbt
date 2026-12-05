// The content-addressed attachment store (attachments.mjs): images under
// objects/<sha[:2]>/<sha>, files under files/<sha[:2]>/<sha>/<leaf>;
// `attachmentId = "sha256:<hex>"`. Uploads return a receipt; GET
// /api/attachments/:id round-trips the bytes. Image refs carry dimensions
// sniffed from the header bytes (PNG/JPEG/GIF/WebP), like the reference.

///|
const ATTACH_IMAGE_MAX_BYTES : Int = 50 * 1024 * 1024

///|
const ATTACH_FILE_MAX_BYTES : Int = 200 * 1024 * 1024

///|
pub struct AttachmentReceipt {
  receipt_id : String
  attachment : Json
  bytes : Bytes
}

///|
fn Service::attachments_dir(self : Service) -> String {
  "\{self.data_dir}/attachments/v1"
}

///|
/// Store one upload. `mediaType` present → image (dimension sniffing);
/// absent → file. Raises with the reference's error text on oversized or
/// undecodable images.
pub async fn Service::store_attachment(
  self : Service,
  name : String,
  media_type : String,
  bytes : Bytes,
) -> AttachmentReceipt raise {
  let is_image = media_type != ""
  let limit = if is_image {
    ATTACH_IMAGE_MAX_BYTES
  } else {
    ATTACH_FILE_MAX_BYTES
  }
  if bytes.length() > limit {
    raise Failure(
      if is_image {
        "image too large (max \{ATTACH_IMAGE_MAX_BYTES} bytes)"
      } else {
        "file too large (max \{ATTACH_FILE_MAX_BYTES} bytes)"
      },
    )
  }
  let digest = @crypto.sha256(bytes)
  let hex = @hex.encode(Bytes::from_fixedarray(digest).clamped_view())
  let attachment_id = "sha256:\{hex}"
  let rel = if is_image {
    "objects/\{hex.substring(end=2)}/\{hex}"
  } else {
    "files/\{hex.substring(end=2)}/\{hex}/\{name}"
  }
  let path = "\{self.attachments_dir()}/\{rel}"
  let dir = match path.rev_find("/") {
    Some(index) => path.substring(end=index)
    None => "."
  }
  let _ = @fs.mkdir(dir, recursive=true, allow_exist=true) catch {
    _ => ()
  }
  if !@fs.exists(path) {
    @fs.write_file(path, bytes)
  }
  let attachment : Json = if is_image {
    let dims = sniff_image_dimensions(bytes)
    match dims {
      Some((width, height)) =>
        Json::object({
          "attachmentId": Json::string(attachment_id),
          "mediaType": Json::string(media_type),
          "bytes": Json::number(bytes.length().to_double()),
          "width": Json::number(width.to_double()),
          "height": Json::number(height.to_double()),
          "name": Json::string(name),
        })
      None =>
        raise Failure("unsupported or corrupt image data for \"\{name}\"")
    }
  } else {
    Json::object({
      "attachmentId": Json::string(attachment_id),
      "name": Json::string(name),
      "bytes": Json::number(bytes.length().to_double()),
    })
  }
  self.receipt_seq = self.receipt_seq + 1
  AttachmentReceipt::{
    receipt_id: "r\{self.receipt_seq}",
    attachment,
    bytes,
  }
}

///|
/// Read one attachment's bytes back (GET /api/attachments/:id). The id is
/// `sha256:<hex>`; the content-addressed location is derivable, so no index
/// is needed. `None` = unknown attachment.
pub async fn Service::read_attachment(self : Service, attachment_id : String) -> Bytes? {
  let hex = match attachment_id.split_once(":") {
    Some(pair) => pair.1.to_string()
    None => return None
  }
  if hex.length() != 64 {
    return None
  }
  // images and single-name files both live in objects/<xx>/<hex>; multi-name
  // file entries live in files/<xx>/<hex>/<leaf> — try objects first.
  let objects = "\{self.attachments_dir()}/objects/\{hex.substring(end=2)}/\{hex}"
  if @fs.exists(objects) {
    let bytes : Bytes = try {
      @fs.read_file(objects).binary()
    } catch {
      _ => return None
    }
    return Some(bytes)
  }
  let dir = "\{self.attachments_dir()}/files/\{hex.substring(end=2)}/\{hex}"
  if @fs.exists(dir) {
    let entries : Array[String] = try {
      @fs.readdir(dir)
    } catch {
      _ => return None
    }
    for entry in entries {
      let bytes : Bytes = try {
        @fs.read_file("\{dir}/\{entry}").binary()
      } catch {
        _ => continue
      }
      return Some(bytes)
    }
  }
  None
}

///|
/// Sniff (width, height) from image header bytes: PNG (IHDR at fixed
/// offset), GIF, JPEG (SOF markers), WebP (VP8/VP8L/VP8X).
pub fn sniff_image_dimensions(bytes : Bytes) -> (Int, Int)? {
  let len = bytes.length()
  if len < 24 {
    return None
  }
  // PNG: 8-byte signature + 4 len + "IHDR" + 4 width + 4 height (BE)
  if bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47 {
    if len < 24 {
      return None
    }
    let width = be32(bytes, 16)
    let height = be32(bytes, 20)
    return Some((width, height))
  }
  // GIF87a/89a: 6-byte header, LE16 width at 6, LE16 height at 8
  if bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46 {
    let width = bytes[6].to_int() + bytes[7].to_int() * 256
    let height = bytes[8].to_int() + bytes[9].to_int() * 256
    return Some((width, height))
  }
  // JPEG: scan SOF0..SOF3/SOF9 markers for dimensions
  if bytes[0] == 0xFF && bytes[1] == 0xD8 {
    let mut index = 2
    while index + 9 < len {
      if bytes[index] != 0xFF {
        index += 1
        continue
      }
      let marker = bytes[index + 1]
      if marker == 0xD8 || marker == 0x01 || (marker >= 0xD0 && marker <= 0xD9) {
        index += 2
        continue
      }
      let seg_len = (bytes[index + 2].to_int() << 8) + bytes[index + 3].to_int()
      let is_sof = (marker >= 0xC0 && marker <= 0xC3) || (marker >= 0xC5 && marker <= 0xC7) || (marker >= 0xC9 && marker <= 0xCB) || (marker >= 0xCD && marker <= 0xCF)
      if is_sof {
        let height = (bytes[index + 5].to_int() << 8) + bytes[index + 6].to_int()
        let width = (bytes[index + 7].to_int() << 8) + bytes[index + 8].to_int()
        return Some((width, height))
      }
      index += 2 + seg_len
    }
    return None
  }
  // WebP: RIFF....WEBP + chunk
  if bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46 && bytes[8] == 0x57 && bytes[9] == 0x45 && bytes[10] == 0x42 && bytes[11] == 0x50 {
    let chunk = le32(bytes, 12)
    if chunk == 0x56503820 {
      // VP8 lossy: dims at offset 26
      if len < 30 {
        return None
      }
      let width = (le16(bytes, 26) & 0x3FFF)
      let height = (le16(bytes, 28) & 0x3FFF)
      return Some((width, height))
    }
    if chunk == 0x5650384C {
      // VP8L lossless: 14-bit width-1 / height-1 packed at offset 21
      if len < 25 {
        return None
      }
      let bits = bytes[21].to_int() + (bytes[22].to_int() << 8) + (bytes[23].to_int() << 16) + (bytes[24].to_int() << 24)
      let width = (bits & 0x3FFF) + 1
      let height = ((bits >> 14) & 0x3FFF) + 1
      return Some((width, height))
    }
    return None
  }
  None
}

///|
fn be32(bytes : Bytes, offset : Int) -> Int {
  (bytes[offset].to_int() << 24) +
  (bytes[offset + 1].to_int() << 16) +
  (bytes[offset + 2].to_int() << 8) +
  bytes[offset + 3].to_int()
}

///|
fn le32(bytes : Bytes, offset : Int) -> Int {
  bytes[offset].to_int() +
  (bytes[offset + 1].to_int() << 8) +
  (bytes[offset + 2].to_int() << 16) +
  (bytes[offset + 3].to_int() << 24)
}

///|
fn le16(bytes : Bytes, offset : Int) -> Int {
  bytes[offset].to_int() + (bytes[offset + 1].to_int() << 8)
}
