// Attachment store: content-addressed, immutable objects under
// <dataDir>/attachments/v1, mirroring the reference attachment-local layout
// (ported from the desktop host's attachments.mjs). Images land in
// objects/<sha[:2]>/<sha> keyed by their exact bytes; files in
// files/<sha[:2]>/<sha>/<leaf-name> so the model's read tool can open the
// real file name. attachmentId is always `sha256:<hex>`.
//
// Deviations from the reference, all deliberate: no sharp normalization
// (original bytes are stored), dimensions come from a header sniffer instead
// of a decoder, and files are written atomically (tmp + rename) without the
// hardlink dedup dance.

import fs from 'node:fs'
import path from 'node:path'
import { createHash, randomUUID } from 'node:crypto'
import type { AttachmentRef } from './types.ts'

const MAX_IMAGE_BYTES = 50 * 1024 * 1024
const MAX_FILE_BYTES = 200 * 1024 * 1024

const root = (dataDir: string) => path.join(dataDir, 'attachments', 'v1')

const sha256 = (buffer: Buffer) => createHash('sha256').update(buffer).digest('hex')

export function sniffImageMediaType(buffer: Buffer): string | null {
  if (buffer.length >= 8 && buffer.subarray(0, 8).equals(Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]))) {
    return 'image/png'
  }
  if (buffer.length >= 6 && buffer.subarray(0, 6).toString('ascii') === 'GIF87a') return 'image/gif'
  if (buffer.length >= 6 && buffer.subarray(0, 6).toString('ascii') === 'GIF89a') return 'image/gif'
  if (buffer.length >= 3 && buffer[0] === 0xff && buffer[1] === 0xd8 && buffer[2] === 0xff) return 'image/jpeg'
  if (
    buffer.length >= 12 &&
    buffer.subarray(0, 4).toString('ascii') === 'RIFF' &&
    buffer.subarray(8, 12).toString('ascii') === 'WEBP'
  ) {
    return 'image/webp'
  }
  return null
}

// Best-effort intrinsic dimensions from the encoded header.
export function sniffImageDimensions(buffer: Buffer, mediaType: string): { width: number; height: number } | null {
  try {
    if (mediaType === 'image/png' && buffer.length >= 24 && buffer.subarray(12, 16).toString('ascii') === 'IHDR') {
      return { width: buffer.readUInt32BE(16), height: buffer.readUInt32BE(20) }
    }
    if (mediaType === 'image/gif' && buffer.length >= 10) {
      return { width: buffer.readUInt16LE(6), height: buffer.readUInt16LE(8) }
    }
    if (mediaType === 'image/webp') {
      const format = buffer.subarray(12, 16).toString('ascii')
      if (format === 'VP8X' && buffer.length >= 30) {
        const width = 1 + (buffer[24] | (buffer[25] << 8) | (buffer[26] << 16))
        const height = 1 + (buffer[27] | (buffer[28] << 8) | (buffer[29] << 16))
        return { width, height }
      }
      if (format === 'VP8 ' && buffer.length >= 30) {
        return { width: buffer.readUInt16LE(26) & 0x3fff, height: buffer.readUInt16LE(28) & 0x3fff }
      }
    }
    if (mediaType === 'image/jpeg') {
      let offset = 2
      while (offset + 9 < buffer.length) {
        if (buffer[offset] !== 0xff) break
        const marker = buffer[offset + 1]
        const length = buffer.readUInt16BE(offset + 2)
        // SOF0..SOF15 except DHT (0xc4), JPG (0xc8), DAC (0xcc)
        if (marker >= 0xc0 && marker <= 0xcf && marker !== 0xc4 && marker !== 0xc8 && marker !== 0xcc) {
          return { height: buffer.readUInt16BE(offset + 5), width: buffer.readUInt16BE(offset + 7) }
        }
        offset += 2 + length
      }
    }
  } catch {
    // fall through
  }
  return null
}

// Strip directories/control characters; keep a readable leaf name.
export function fileLeafName(name: unknown): string {
  const base = String(name ?? 'file').split(/[/\\]/).pop() ?? 'file'
  const cleaned = base.replace(/[\x00-\x1f\x7f]/g, '').trim()
  return cleaned === '' ? 'file' : cleaned.slice(0, 180)
}

function writeAtomic(target: string, buffer: Buffer): void {
  fs.mkdirSync(path.dirname(target), { recursive: true })
  const tmp = path.join(path.dirname(target), `.tmp-${randomUUID()}`)
  fs.writeFileSync(tmp, buffer, { mode: 0o400 })
  fs.renameSync(tmp, target)
}

export function storeImage(
  dataDir: string,
  buffer: Buffer,
  { name, mediaType }: { name?: string; mediaType?: string } = {},
): AttachmentRef {
  if (buffer.length === 0) throw new Error('image is empty')
  if (buffer.length > MAX_IMAGE_BYTES) throw new Error(`image exceeds ${MAX_IMAGE_BYTES} bytes`)
  const type = mediaType ?? sniffImageMediaType(buffer)
  if (!type) throw new Error('unsupported image media type')
  const dimensions = sniffImageDimensions(buffer, type)
  if (!dimensions || !dimensions.width || !dimensions.height) {
    throw new Error(`cannot read image dimensions for ${type}`)
  }
  const digest = sha256(buffer)
  writeAtomic(path.join(root(dataDir), 'objects', digest.slice(0, 2), digest), buffer)
  const ref: AttachmentRef = {
    attachmentId: `sha256:${digest}`,
    mediaType: type,
    bytes: buffer.length,
    width: dimensions.width,
    height: dimensions.height,
  }
  if (name) ref.name = String(name)
  return ref
}

export function storeFile(dataDir: string, buffer: Buffer, name: unknown): AttachmentRef & { path: string } {
  if (buffer.length > MAX_FILE_BYTES) throw new Error(`file exceeds ${MAX_FILE_BYTES} bytes`)
  const leaf = fileLeafName(name)
  const digest = sha256(buffer)
  const filePath = path.join(root(dataDir), 'files', digest.slice(0, 2), digest, leaf)
  writeAtomic(filePath, buffer)
  return {
    attachmentId: `sha256:${digest}`,
    name: leaf,
    bytes: buffer.length,
    path: filePath,
  }
}

export function attachmentPath(dataDir: string, attachmentId: unknown, name?: string): string | null {
  const match = /^sha256:([0-9a-f]{64})$/.exec(String(attachmentId ?? ''))
  if (!match) return null
  const digest = match[1]
  if (name !== undefined) {
    return path.join(root(dataDir), 'files', digest.slice(0, 2), digest, fileLeafName(name))
  }
  return path.join(root(dataDir), 'objects', digest.slice(0, 2), digest)
}

// Locate the stored bytes behind an attachment id for reading back: images
// live at objects/<sha>; files at files/<sha>/<leaf>. A file resolves by its
// leaf `name`, or — when no name is given (or that leaf is absent) — through
// its digest directory, provided exactly one leaf was stored under it.
export function resolveAttachmentPath(dataDir: string, attachmentId: unknown, name?: string): string | null {
  const objectsPath = attachmentPath(dataDir, attachmentId)
  if (!objectsPath) return null
  if (fs.existsSync(objectsPath)) return objectsPath
  const named = name === undefined ? null : attachmentPath(dataDir, attachmentId, name)
  if (named && fs.existsSync(named)) return named
  const digest = String(attachmentId).slice('sha256:'.length)
  const dir = path.join(root(dataDir), 'files', digest.slice(0, 2), digest)
  let leaves: string[]
  try {
    leaves = fs.readdirSync(dir)
  } catch {
    return null
  }
  return leaves.length === 1 ? path.join(dir, leaves[0]) : null
}

// Resolve a durable ref against the store: images come back with a data URL
// payload for the provider request, files with the read-only path their
// handle text advertises.
export function resolveForRequest(
  dataDir: string,
  ref: AttachmentRef,
): (AttachmentRef & { dataUrl?: string; path?: string }) | null {
  if (ref.mediaType) {
    const objectPath = attachmentPath(dataDir, ref.attachmentId)
    if (!objectPath || !fs.existsSync(objectPath)) return null
    const data = fs.readFileSync(objectPath)
    return { ...ref, dataUrl: `data:${ref.mediaType};base64,${data.toString('base64')}` }
  }
  const filePath = attachmentPath(dataDir, ref.attachmentId, ref.name)
  if (!filePath || !fs.existsSync(filePath)) return null
  return { ...ref, path: filePath }
}

interface RequestBlock {
  type?: string
  attachment?: AttachmentRef
  dataUrl?: string
  offloaded?: boolean
  handleText?: string
}

// Resolve durable attachment refs against the store before the provider
// dispatch (ported from the desktop harness-worker): images gain a `dataUrl`
// (llm-fetch turns them into image_url parts), files gain a `handleText`
// pointing at their read-only copy. An unresolvable image is marked offloaded
// (placeholder text); an unresolvable file degrades to a generic handle.
export function resolveRequestAttachments(requestJson: string, dataDir: string): string {
  let parsed: { messages?: { content?: RequestBlock[] }[] }
  try {
    parsed = JSON.parse(requestJson)
  } catch {
    return requestJson
  }
  for (const message of parsed.messages ?? []) {
    if (!Array.isArray(message.content)) continue
    for (const block of message.content) {
      if (block?.type === 'image' && block.attachment) {
        const resolved = resolveForRequest(dataDir, block.attachment)
        if (resolved) block.dataUrl = resolved.dataUrl
        else block.offloaded = true
      } else if (block?.type === 'file' && block.attachment) {
        const resolved = resolveForRequest(dataDir, block.attachment)
        block.handleText = resolved
          ? `[File "${block.attachment.name}" (${block.attachment.bytes} bytes, ${block.attachment.attachmentId}): verbatim read-only copy saved at "${resolved.path}". Read that path with your file tools when its contents are needed.]`
          : `[File "${block.attachment.name}": unavailable]`
      }
    }
  }
  return JSON.stringify(parsed)
}
