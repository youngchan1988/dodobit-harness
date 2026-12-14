package harness

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

const (
	maxImageBytes = 50 * 1024 * 1024
	maxFileBytes  = 200 * 1024 * 1024
)

// Attachment store: content-addressed objects under
// <dataDir>/attachments/v1. Images live in objects/<sha[:2]>/<sha>; files in
// files/<sha[:2]>/<sha>/<leaf>. attachmentId is always sha256:<hex>.

func attachmentsRoot(dataDir string) string {
	return filepath.Join(dataDir, "attachments", "v1")
}

func sniffImageMediaType(buffer []byte) string {
	if len(buffer) >= 8 && string(buffer[:8]) == string([]byte{0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a}) {
		return "image/png"
	}
	if len(buffer) >= 6 && (string(buffer[:6]) == "GIF87a" || string(buffer[:6]) == "GIF89a") {
		return "image/gif"
	}
	if len(buffer) >= 3 && buffer[0] == 0xff && buffer[1] == 0xd8 && buffer[2] == 0xff {
		return "image/jpeg"
	}
	if len(buffer) >= 12 && string(buffer[:4]) == "RIFF" && string(buffer[8:12]) == "WEBP" {
		return "image/webp"
	}
	return ""
}

func sniffImageDimensions(buffer []byte, mediaType string) (int64, int64, bool) {
	be16 := func(offset int) int64 { return int64(buffer[offset])<<8 | int64(buffer[offset+1]) }
	be32 := func(offset int) int64 {
		return int64(buffer[offset])<<24 | int64(buffer[offset+1])<<16 | int64(buffer[offset+2])<<8 | int64(buffer[offset+3])
	}
	le16 := func(offset int) int64 { return int64(buffer[offset]) | int64(buffer[offset+1])<<8 }
	switch mediaType {
	case "image/png":
		if len(buffer) >= 24 && string(buffer[12:16]) == "IHDR" {
			return be32(16), be32(20), true
		}
	case "image/gif":
		if len(buffer) >= 10 {
			return le16(6), le16(8), true
		}
	case "image/webp":
		if len(buffer) >= 30 {
			format := string(buffer[12:16])
			if format == "VP8X" {
				width := 1 + (int64(buffer[24]) | int64(buffer[25])<<8 | int64(buffer[26])<<16)
				height := 1 + (int64(buffer[27]) | int64(buffer[28])<<8 | int64(buffer[29])<<16)
				return width, height, true
			}
			if format == "VP8 " {
				return le16(26) & 0x3fff, le16(28) & 0x3fff, true
			}
		}
	case "image/jpeg":
		offset := 2
		for offset+9 < len(buffer) {
			if buffer[offset] != 0xff {
				break
			}
			marker := buffer[offset+1]
			length := int(be16(offset + 2))
			if marker >= 0xc0 && marker <= 0xcf && marker != 0xc4 && marker != 0xc8 && marker != 0xcc {
				return be16(offset + 7), be16(offset + 5), true
			}
			offset += 2 + length
		}
	}
	return 0, 0, false
}

func fileLeafName(name string) string {
	base := name
	if index := strings.LastIndexAny(base, "/\\"); index >= 0 {
		base = base[index+1:]
	}
	cleaned := strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f {
			return -1
		}
		return r
	}, base)
	cleaned = strings.TrimSpace(cleaned)
	if cleaned == "" {
		return "file"
	}
	runes := []rune(cleaned)
	if len(runes) > 180 {
		runes = runes[:180]
	}
	return string(runes)
}

func writeAtomic(target string, buffer []byte) error {
	if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
		return err
	}
	tmp := filepath.Join(filepath.Dir(target), fmt.Sprintf(".tmp-%d-%d", os.Getpid(), len(buffer)))
	if err := os.WriteFile(tmp, buffer, 0o400); err != nil {
		return err
	}
	return os.Rename(tmp, target)
}

func storeImage(dataDir string, buffer []byte, name, mediaType string) (AttachmentRef, error) {
	if len(buffer) == 0 {
		return AttachmentRef{}, fmt.Errorf("image is empty")
	}
	if len(buffer) > maxImageBytes {
		return AttachmentRef{}, fmt.Errorf("image exceeds %d bytes", maxImageBytes)
	}
	if mediaType == "" {
		mediaType = sniffImageMediaType(buffer)
	}
	if mediaType == "" {
		return AttachmentRef{}, fmt.Errorf("unsupported image media type")
	}
	width, height, ok := sniffImageDimensions(buffer, mediaType)
	if !ok || width == 0 || height == 0 {
		return AttachmentRef{}, fmt.Errorf("cannot read image dimensions for %s", mediaType)
	}
	digest := sha256Hex(buffer)
	if err := writeAtomic(filepath.Join(attachmentsRoot(dataDir), "objects", digest[:2], digest), buffer); err != nil {
		return AttachmentRef{}, err
	}
	return AttachmentRef{
		AttachmentID: "sha256:" + digest,
		MediaType:    mediaType,
		Bytes:        int64(len(buffer)),
		Width:        width,
		Height:       height,
		Name:         name,
	}, nil
}

func storeFile(dataDir string, buffer []byte, name string) (AttachmentRef, string, error) {
	if len(buffer) > maxFileBytes {
		return AttachmentRef{}, "", fmt.Errorf("file exceeds %d bytes", maxFileBytes)
	}
	leaf := fileLeafName(name)
	digest := sha256Hex(buffer)
	target := filepath.Join(attachmentsRoot(dataDir), "files", digest[:2], digest, leaf)
	if err := writeAtomic(target, buffer); err != nil {
		return AttachmentRef{}, "", err
	}
	return AttachmentRef{
		AttachmentID: "sha256:" + digest,
		Bytes:        int64(len(buffer)),
		Name:         leaf,
	}, target, nil
}

func digestOf(attachmentID string) (string, bool) {
	digest, ok := strings.CutPrefix(attachmentID, "sha256:")
	if !ok || len(digest) != 64 {
		return "", false
	}
	for _, r := range digest {
		if !((r >= '0' && r <= '9') || (r >= 'a' && r <= 'f')) {
			return "", false
		}
	}
	return digest, true
}

func attachmentPath(dataDir, attachmentID, name string) (string, bool) {
	digest, ok := digestOf(attachmentID)
	if !ok {
		return "", false
	}
	if name != "" {
		return filepath.Join(attachmentsRoot(dataDir), "files", digest[:2], digest, fileLeafName(name)), true
	}
	return filepath.Join(attachmentsRoot(dataDir), "objects", digest[:2], digest), true
}

func resolveAttachmentPath(dataDir, attachmentID, name string) (string, bool) {
	objects, ok := attachmentPath(dataDir, attachmentID, "")
	if !ok {
		return "", false
	}
	if _, err := os.Stat(objects); err == nil {
		return objects, true
	}
	if name != "" {
		if named, ok := attachmentPath(dataDir, attachmentID, name); ok {
			if _, err := os.Stat(named); err == nil {
				return named, true
			}
		}
	}
	digest, _ := digestOf(attachmentID)
	dir := filepath.Join(attachmentsRoot(dataDir), "files", digest[:2], digest)
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) != 1 {
		return "", false
	}
	return filepath.Join(dir, entries[0].Name()), true
}

func resolveForRequest(dataDir string, ref AttachmentRef) (map[string]any, bool) {
	resolved := map[string]any{
		"attachmentId": ref.AttachmentID,
		"bytes":        ref.Bytes,
	}
	if ref.MediaType != "" {
		path, ok := attachmentPath(dataDir, ref.AttachmentID, "")
		if !ok {
			return nil, false
		}
		raw, err := os.ReadFile(path)
		if err != nil {
			return nil, false
		}
		resolved["mediaType"] = ref.MediaType
		resolved["dataUrl"] = "data:" + ref.MediaType + ";base64," + base64.StdEncoding.EncodeToString(raw)
		return resolved, true
	}
	path, ok := attachmentPath(dataDir, ref.AttachmentID, ref.Name)
	if !ok {
		return nil, false
	}
	if _, err := os.Stat(path); err != nil {
		return nil, false
	}
	resolved["name"] = ref.Name
	resolved["path"] = path
	return resolved, true
}

// resolveRequestAttachments resolves durable refs inside a provider request:
// images gain dataUrl (or offloaded), files handleText.
func resolveRequestAttachments(requestJSON, dataDir string) string {
	var parsed map[string]any
	if err := json.Unmarshal([]byte(requestJSON), &parsed); err != nil {
		return requestJSON
	}
	messages, _ := parsed["messages"].([]any)
	for _, entry := range messages {
		message, ok := entry.(map[string]any)
		if !ok {
			continue
		}
		blocks, _ := message["content"].([]any)
		for _, blockEntry := range blocks {
			block, ok := blockEntry.(map[string]any)
			if !ok {
				continue
			}
			rawRef, ok := block["attachment"]
			if !ok {
				continue
			}
			raw, _ := json.Marshal(rawRef)
			var ref AttachmentRef
			if err := json.Unmarshal(raw, &ref); err != nil {
				continue
			}
			switch block["type"] {
			case "image":
				if resolved, ok := resolveForRequest(dataDir, ref); ok {
					block["dataUrl"] = resolved["dataUrl"]
				} else {
					block["offloaded"] = true
				}
			case "file":
				if resolved, ok := resolveForRequest(dataDir, ref); ok {
					block["handleText"] = fmt.Sprintf(
						"[File %q (%d bytes, %s): verbatim read-only copy saved at %q. Read that path with your file tools when its contents are needed.]",
						ref.Name, ref.Bytes, ref.AttachmentID, resolved["path"],
					)
				} else {
					block["handleText"] = fmt.Sprintf("[File %q: unavailable]", ref.Name)
				}
			}
		}
	}
	out, err := json.Marshal(parsed)
	if err != nil {
		return requestJSON
	}
	return string(out)
}

// --- facade-side receipt API ----------------------------------------------

// UploadFile stores bytes content-addressed and registers an in-memory
// receipt (valid until Close). With mediaType the upload is staged as an
// image; otherwise it is a verbatim file.
func (b *Backend) UploadFile(data []byte, name, mediaType string) (UploadResult, error) {
	var ref AttachmentRef
	var err error
	if mediaType != "" {
		ref, err = storeImage(b.dataDir, data, name, mediaType)
	} else {
		ref, _, err = storeFile(b.dataDir, data, name)
	}
	if err != nil {
		return UploadResult{}, err
	}
	b.receiptsMu.Lock()
	b.receiptSeq++
	receiptID := fmt.Sprintf("r%d", b.receiptSeq)
	b.receipts[receiptID] = ref
	b.receiptsMu.Unlock()
	return UploadResult{ReceiptID: receiptID, Attachment: ref}, nil
}

// GetAttachment reads stored attachment bytes back (name picks one of several
// file leaves).
func (b *Backend) GetAttachment(attachmentID, name string) ([]byte, error) {
	path, ok := resolveAttachmentPath(b.dataDir, attachmentID, name)
	if !ok {
		return nil, newError("no such attachment: %s", attachmentID)
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, newError("no such attachment: %s", attachmentID)
	}
	return data, nil
}

func (b *Backend) receipt(receiptID string) (AttachmentRef, error) {
	b.receiptsMu.Lock()
	defer b.receiptsMu.Unlock()
	ref, ok := b.receipts[receiptID]
	if !ok {
		return AttachmentRef{}, newError("unknown receipt: %s", receiptID)
	}
	return ref, nil
}
