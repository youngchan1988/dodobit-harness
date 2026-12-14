package harness

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"
)

const (
	shellDefaultTimeout = 120 * time.Second
	shellMaxTimeout     = 600 * time.Second
	shellMaxStreamBytes = 64 * 1024
	readMaxBytes        = 51200
	readMaxLines        = 2000
	readMaxLineLength   = 2000
	globMaxResults      = 100
	grepMaxMatches      = 250
	grepMaxLineChars    = 2000
	grepMaxFileBytes    = 1024 * 1024
	jobLiveBytes        = 256 * 1024
)

var skipDirs = map[string]bool{
	".git": true, "node_modules": true, ".venv": true,
	"__pycache__": true, "dist": true, "target": true,
}

type streamWindow struct {
	mu    sync.Mutex
	base  int
	data  []byte
	lossy bool
}

func (w *streamWindow) append(data []byte) {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.data = append(w.data, data...)
	if len(w.data) > jobLiveBytes {
		excess := len(w.data) - jobLiveBytes
		w.data = w.data[excess:]
		w.base += excess
		w.lossy = true
	}
}

func (w *streamWindow) read(from int) (string, int, bool) {
	w.mu.Lock()
	defer w.mu.Unlock()
	next := w.base + len(w.data)
	lossy := w.lossy || from < w.base
	if from < w.base {
		return string(w.data), next, true
	}
	start := from - w.base
	if start > len(w.data) {
		start = len(w.data)
	}
	return string(w.data[start:]), next, lossy
}

type backgroundJob struct {
	cmd      *exec.Cmd
	stdout   *streamWindow
	stderr   *streamWindow
	mu       sync.Mutex
	exited   bool
	exitCode *int
}

type execSeam struct {
	dataDir   string
	skillRoots []map[string]any
	observed  map[string]string
	jobs      map[string]*backgroundJob
	nextJob   int
	mu        sync.Mutex
}

func newExecSeam(dataDir string) *execSeam {
	home, _ := os.UserHomeDir()
	return &execSeam{
		dataDir: dataDir,
		skillRoots: []map[string]any{
			{"path": filepath.Join(dataDir, "skills"), "source": "custom", "rank": 300, "writable": true},
			{"path": filepath.Join(home, ".dsh", "skills"), "source": "user", "rank": 400, "writable": false},
			{"path": filepath.Join(home, ".agents", "skills"), "source": "user", "rank": 500, "writable": false},
		},
		observed: map[string]string{},
		jobs:     map[string]*backgroundJob{},
	}
}

func okEnvelope(data any) string {
	raw, _ := json.Marshal(map[string]any{"ok": true, "data": data})
	return string(raw)
}

func errEnvelope(err error) string {
	raw, _ := json.Marshal(map[string]any{"ok": false, "error": err.Error()})
	return string(raw)
}

func (e *execSeam) exec(requestJSON string) string {
	var request map[string]any
	if err := json.Unmarshal([]byte(requestJSON), &request); err != nil {
		return errEnvelope(fmt.Errorf("invalid exec request: %w", err))
	}
	op, _ := request["op"].(string)
	base := homeDir()
	if cwd, ok := request["cwd"].(string); ok && cwd != "" {
		base = cwd
	}
	var data any
	var err error
	switch op {
	case "shell":
		data, err = e.shell(request, base)
	case "read":
		data, err = e.read(request, base)
	case "write":
		data, err = e.write(request, base)
	case "edit":
		data, err = e.edit(request, base)
	case "glob":
		data, err = e.globOp(request, base)
	case "grep":
		data, err = e.grepOp(request, base)
	case "job_spawn":
		data, err = e.jobSpawn(request, base)
	case "job_read":
		data, err = e.jobRead(request)
	case "job_kill":
		data, err = e.jobKill(request)
	case "skill_roots":
		data = map[string]any{"roots": e.skillRoots}
	case "skill_list_dir":
		data, err = e.skillListDir(request)
	case "skill_read_text":
		data, err = e.skillReadText(request)
	case "plugin_tool":
		entry, _ := request["entryId"].(string)
		err = fmt.Errorf("no plugin handler for %s", entry)
	case "ptc_run":
		err = fmt.Errorf("ptc sandbox is not available in this backend build")
	case "mcp_tool":
		err = fmt.Errorf("mcp proxy tools are not available in this backend build")
	default:
		err = fmt.Errorf("unknown op: %s", op)
	}
	if err != nil {
		return errEnvelope(err)
	}
	return okEnvelope(data)
}

func (e *execSeam) dispose() {
	e.mu.Lock()
	jobs := e.jobs
	e.jobs = map[string]*backgroundJob{}
	e.mu.Unlock()
	for _, job := range jobs {
		signalGroup(job.cmd.Process.Pid, syscall.SIGTERM)
	}
	time.Sleep(200 * time.Millisecond)
	for _, job := range jobs {
		signalGroup(job.cmd.Process.Pid, syscall.SIGKILL)
	}
}

func (e *execSeam) listReferences(cwd, query string, max int) []ReferenceCandidate {
	needle := strings.ToLower(query)
	out := []ReferenceCandidate{}
	var walk func(dir, prefix string)
	walk = func(dir, prefix string) {
		if len(out) >= max {
			return
		}
		entries, err := os.ReadDir(dir)
		if err != nil {
			return
		}
		sort.Slice(entries, func(i, j int) bool { return entries[i].Name() < entries[j].Name() })
		for _, entry := range entries {
			if len(out) >= max {
				return
			}
			name := entry.Name()
			if entry.IsDir() && skipDirs[name] {
				continue
			}
			relative := name
			if prefix != "" {
				relative = prefix + "/" + name
			}
			if strings.Contains(strings.ToLower(relative), needle) {
				kind, path := "file", relative
				if entry.IsDir() {
					kind, path = "folder", relative+"/"
				}
				out = append(out, ReferenceCandidate{Path: path, Kind: kind})
			}
			if entry.IsDir() {
				walk(filepath.Join(dir, name), relative)
			}
		}
	}
	walk(cwd, "")
	return out
}

// --- shell -----------------------------------------------------------------

func (e *execSeam) shell(request map[string]any, base string) (any, error) {
	command, err := stringField(request, "command")
	if err != nil {
		return nil, err
	}
	timeoutMs := intField(request, "timeoutMs", int(shellDefaultTimeout/time.Millisecond))
	if timeoutMs > int(shellMaxTimeout/time.Millisecond) {
		timeoutMs = int(shellMaxTimeout / time.Millisecond)
	}
	workdir := base
	if dir, ok := request["workdir"].(string); ok && dir != "" {
		workdir = resolvePath(base, dir)
	}
	cmd := exec.Command("/bin/bash", "-c", command)
	cmd.Dir = workdir
	cmd.Env = append(os.Environ(), "NO_COLOR=1", "TERM=dumb")
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	stderr, err := cmd.StderrPipe()
	if err != nil {
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	outBuf, errBuf := &cappedBuffer{cap: shellMaxStreamBytes}, &cappedBuffer{cap: shellMaxStreamBytes}
	var readers sync.WaitGroup
	readers.Add(2)
	go func() { defer readers.Done(); _, _ = io.Copy(outBuf, stdout) }()
	go func() { defer readers.Done(); _, _ = io.Copy(errBuf, stderr) }()

	timedOut := false
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	select {
	case err = <-done:
	case <-time.After(time.Duration(timeoutMs) * time.Millisecond):
		timedOut = true
		_ = cmd.Process.Kill()
		err = <-done
	}
	readers.Wait()
	var exitCode *int
	var signal *int
	if cmd.ProcessState != nil {
		code := cmd.ProcessState.ExitCode()
		exitCode = &code
		if status, ok := cmd.ProcessState.Sys().(syscall.WaitStatus); ok && status.Signaled() {
			sig := int(status.Signal())
			signal = &sig
		}
	}
	_ = err
	return map[string]any{
		"stdout":          outBuf.String(),
		"stderr":          errBuf.String(),
		"stdoutTruncated": outBuf.truncated,
		"stderrTruncated": errBuf.truncated,
		"exitCode":        exitCode,
		"signal":          signal,
		"timedOut":        timedOut,
		"timeoutMs":       timeoutMs,
	}, nil
}

type cappedBuffer struct {
	mu        sync.Mutex
	data      []byte
	cap       int
	truncated bool
}

func (b *cappedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	room := b.cap - len(b.data)
	if room > 0 {
		keep := len(p)
		if keep > room {
			keep = room
		}
		b.data = append(b.data, p[:keep]...)
	}
	if len(p) > room {
		b.truncated = true
	}
	return len(p), nil
}

func (b *cappedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return string(b.data)
}

// --- filesystem ------------------------------------------------------------

func (e *execSeam) read(request map[string]any, base string) (any, error) {
	path, err := stringField(request, "path")
	if err != nil {
		return nil, err
	}
	full := resolvePath(base, path)
	content, err := os.ReadFile(full)
	if err != nil {
		return nil, fmt.Errorf("%w: %s", err, full)
	}
	hash := sha256Hex(content)
	offset := intField(request, "offset", 0)
	limit := intField(request, "limit", readMaxLines)
	if limit > readMaxLines {
		limit = readMaxLines
	}
	maxLine := intField(request, "maxLineLength", readMaxLineLength)
	allLines := splitLines(string(content))
	lines := []string{}
	bytes := 0
	truncated := false
	for index := offset; index < len(allLines) && index < offset+limit; index++ {
		clipped := truncateChars(allLines[index], maxLine)
		bytes += len(clipped) + 1
		if bytes > readMaxBytes {
			truncated = true
			break
		}
		lines = append(lines, clipped)
	}
	e.mu.Lock()
	e.observed[canonicalPath(full)] = hash
	e.mu.Unlock()
	return map[string]any{
		"path":           full,
		"lines":          lines,
		"startLine":      offset + 1,
		"totalLines":     len(allLines),
		"bytesTruncated": truncated,
		"hash":           hash,
	}, nil
}

func (e *execSeam) write(request map[string]any, base string) (any, error) {
	path, err := stringField(request, "path")
	if err != nil {
		return nil, err
	}
	content, err := stringField(request, "content")
	if err != nil {
		return nil, err
	}
	full := resolvePath(base, path)
	old := ""
	existed := false
	if raw, err := os.ReadFile(full); err == nil {
		existed, old = true, string(raw)
	}
	if existed {
		if err := e.requireObserved(full, old); err != nil {
			return nil, err
		}
	}
	if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
		return nil, err
	}
	if err := os.WriteFile(full, []byte(content), 0o600); err != nil {
		return nil, err
	}
	hash := sha256Hex([]byte(content))
	e.mu.Lock()
	e.observed[canonicalPath(full)] = hash
	e.mu.Unlock()
	return map[string]any{
		"path":    full,
		"created": !existed,
		"hash":    hash,
		"diff":    computeDiff(old, content),
	}, nil
}

func (e *execSeam) edit(request map[string]any, base string) (any, error) {
	path, err := stringField(request, "path")
	if err != nil {
		return nil, err
	}
	oldString, err := stringField(request, "oldString")
	if err != nil {
		return nil, err
	}
	newString, err := stringField(request, "newString")
	if err != nil {
		return nil, err
	}
	replaceAll, _ := request["replaceAll"].(bool)
	if oldString == "" {
		return nil, fmt.Errorf("oldString must not be empty")
	}
	if oldString == newString {
		return nil, fmt.Errorf("oldString and newString are identical")
	}
	full := resolvePath(base, path)
	raw, err := os.ReadFile(full)
	if err != nil {
		return nil, fmt.Errorf("%w: %s", err, full)
	}
	content := string(raw)
	if err := e.requireObserved(full, content); err != nil {
		return nil, err
	}
	count := strings.Count(content, oldString)
	if count == 0 {
		return nil, fmt.Errorf("oldString not found in %s", full)
	}
	if count > 1 && !replaceAll {
		return nil, fmt.Errorf("oldString matches %d places in %s; pass replaceAll to replace them all", count, full)
	}
	updated := content
	if replaceAll {
		updated = strings.ReplaceAll(content, oldString, newString)
	} else {
		updated = strings.Replace(content, oldString, newString, 1)
	}
	if err := os.WriteFile(full, []byte(updated), 0o600); err != nil {
		return nil, err
	}
	hash := sha256Hex([]byte(updated))
	e.mu.Lock()
	e.observed[canonicalPath(full)] = hash
	e.mu.Unlock()
	return map[string]any{
		"path":  full,
		"count": count,
		"hash":  hash,
		"diff":  computeDiff(content, updated),
	}, nil
}

func (e *execSeam) requireObserved(path, current string) error {
	e.mu.Lock()
	observed, ok := e.observed[canonicalPath(path)]
	e.mu.Unlock()
	if !ok {
		return fmt.Errorf("file must be read before writing: %s", path)
	}
	if observed != sha256Hex([]byte(current)) {
		return fmt.Errorf("file changed since it was read: %s", path)
	}
	return nil
}

func (e *execSeam) globOp(request map[string]any, base string) (any, error) {
	pattern, err := stringField(request, "pattern")
	if err != nil {
		return nil, err
	}
	root := base
	if path, ok := request["path"].(string); ok && path != "" {
		root = resolvePath(base, path)
	}
	max := intField(request, "maxResults", globMaxResults)
	if max > globMaxResults {
		max = globMaxResults
	}
	matcher, err := compileGlob(pattern, !strings.Contains(pattern, "/"))
	if err != nil {
		return nil, err
	}
	type match struct {
		relative string
		modified time.Time
	}
	matches := []match{}
	walkFiles(root, func(full, relative string) bool {
		target := relative
		if matcher.basenameOnly {
			target = filepath.Base(full)
		}
		if matcher.re.MatchString(target) {
			info, _ := os.Stat(full)
			modified := time.Time{}
			if info != nil {
				modified = info.ModTime()
			}
			matches = append(matches, match{relative: relative, modified: modified})
		}
		return true
	})
	sort.Slice(matches, func(i, j int) bool { return matches[i].modified.After(matches[j].modified) })
	total := len(matches)
	files := []string{}
	for _, entry := range matches {
		if len(files) >= max {
			break
		}
		files = append(files, entry.relative)
	}
	return map[string]any{"files": files, "total": total, "truncated": total > max}, nil
}

func (e *execSeam) grepOp(request map[string]any, base string) (any, error) {
	pattern, err := stringField(request, "pattern")
	if err != nil {
		return nil, err
	}
	re, err := regexp.Compile(pattern)
	if err != nil {
		return nil, fmt.Errorf("invalid pattern: %w", err)
	}
	root := base
	if path, ok := request["path"].(string); ok && path != "" {
		root = resolvePath(base, path)
	}
	var include *globMatcher
	if pattern, ok := request["include"].(string); ok && pattern != "" {
		include, err = compileGlob(pattern, true)
		if err != nil {
			return nil, err
		}
	}
	max := intField(request, "maxMatches", grepMaxMatches)
	if max > grepMaxMatches {
		max = grepMaxMatches
	}
	matches := []map[string]any{}
	filesSearched := 0
	truncated := false
	walkFiles(root, func(full, relative string) bool {
		if len(matches) >= max {
			truncated = true
			return false
		}
		if include != nil && !include.re.MatchString(filepath.Base(full)) {
			return true
		}
		info, err := os.Stat(full)
		if err != nil || !info.Mode().IsRegular() || info.Size() > grepMaxFileBytes {
			return true
		}
		raw, err := os.ReadFile(full)
		if err != nil {
			return true
		}
		head := raw
		if len(head) > 8192 {
			head = head[:8192]
		}
		for _, b := range head {
			if b == 0 {
				return true
			}
		}
		filesSearched++
		for index, line := range splitLines(string(raw)) {
			if re.MatchString(line) {
				matches = append(matches, map[string]any{
					"file": relative, "line": index + 1, "text": truncateChars(line, grepMaxLineChars),
				})
				if len(matches) >= max {
					truncated = true
					return false
				}
			}
		}
		return true
	})
	return map[string]any{
		"matches":       matches,
		"total":         filesSearched,
		"truncated":     truncated,
		"filesSearched": filesSearched,
	}, nil
}

// --- background jobs -------------------------------------------------------

func (e *execSeam) jobSpawn(request map[string]any, base string) (any, error) {
	command, err := stringField(request, "command")
	if err != nil {
		return nil, err
	}
	workdir := base
	if dir, ok := request["workdir"].(string); ok && dir != "" {
		workdir = resolvePath(base, dir)
	}
	cmd := exec.Command("/bin/bash", "-c", command)
	cmd.Dir = workdir
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	stderr, err := cmd.StderrPipe()
	if err != nil {
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	job := &backgroundJob{cmd: cmd, stdout: &streamWindow{}, stderr: &streamWindow{}}
	go func() {
		var readers sync.WaitGroup
		readers.Add(2)
		go func() { defer readers.Done(); drainPipe(stdout, job.stdout) }()
		go func() { defer readers.Done(); drainPipe(stderr, job.stderr) }()
		readers.Wait()
		_ = cmd.Wait()
		job.mu.Lock()
		job.exited = true
		if cmd.ProcessState != nil {
			code := cmd.ProcessState.ExitCode()
			job.exitCode = &code
		}
		job.mu.Unlock()
	}()
	e.mu.Lock()
	e.nextJob++
	id := fmt.Sprintf("job-%d", e.nextJob)
	e.jobs[id] = job
	e.mu.Unlock()
	return map[string]any{"jobId": id, "cwd": workdir}, nil
}

func drainPipe(reader io.ReadCloser, window *streamWindow) {
	buffer := make([]byte, 8192)
	for {
		n, err := reader.Read(buffer)
		if n > 0 {
			window.append(buffer[:n])
		}
		if err != nil {
			return
		}
	}
}

func (e *execSeam) jobRead(request map[string]any) (any, error) {
	id, err := stringField(request, "jobId")
	if err != nil {
		return nil, err
	}
	e.mu.Lock()
	job := e.jobs[id]
	e.mu.Unlock()
	if job == nil {
		return nil, fmt.Errorf("unknown job: %s", id)
	}
	job.mu.Lock()
	exited, exitCode := job.exited, job.exitCode
	job.mu.Unlock()
	window := job.stdout
	if channel, _ := request["channel"].(string); channel == "stderr" {
		window = job.stderr
	}
	from := intField(request, "from", 0)
	text, next, lossy := window.read(from)
	var code any
	if exitCode != nil {
		code = *exitCode
	}
	return map[string]any{
		"text": text, "nextOffset": next, "lossy": lossy,
		"exited": exited, "exitCode": code, "signal": nil,
	}, nil
}

func (e *execSeam) jobKill(request map[string]any) (any, error) {
	id, err := stringField(request, "jobId")
	if err != nil {
		return nil, err
	}
	e.mu.Lock()
	job := e.jobs[id]
	e.mu.Unlock()
	if job == nil {
		return nil, fmt.Errorf("unknown job: %s", id)
	}
	pid := job.cmd.Process.Pid
	signalGroup(pid, syscall.SIGTERM)
	go func() {
		time.Sleep(3 * time.Second)
		signalGroup(pid, syscall.SIGKILL)
	}()
	return map[string]any{"killed": true}, nil
}

func signalGroup(pid int, signal syscall.Signal) {
	_ = syscall.Kill(-pid, signal)
}

// --- skills ----------------------------------------------------------------

func (e *execSeam) skillListDir(request map[string]any) (any, error) {
	dir, err := stringField(request, "path")
	if err != nil {
		return nil, err
	}
	entries := []map[string]any{}
	items, err := os.ReadDir(dir)
	if err == nil {
		for _, entry := range items {
			entryType := "other"
			if entry.IsDir() {
				entryType = "directory"
			} else if info, err := entry.Info(); err == nil && info.Mode().IsRegular() {
				entryType = "file"
			}
			entries = append(entries, map[string]any{
				"name": entry.Name(), "entryType": entryType,
				"path": filepath.Join(dir, entry.Name()),
			})
		}
	}
	return map[string]any{"entries": entries}, nil
}

func (e *execSeam) skillReadText(request map[string]any) (any, error) {
	path, err := stringField(request, "path")
	if err != nil {
		return nil, err
	}
	raw, err := os.ReadFile(path)
	var text any
	if err == nil {
		text = string(raw)
	}
	return map[string]any{"text": text}, nil
}

// --- helpers ---------------------------------------------------------------

func homeDir() string {
	home, _ := os.UserHomeDir()
	return home
}

func resolvePath(base, path string) string {
	if filepath.IsAbs(path) {
		return path
	}
	return filepath.Join(base, path)
}

func canonicalPath(path string) string {
	if resolved, err := filepath.EvalSymlinks(path); err == nil {
		return resolved
	}
	if absolute, err := filepath.Abs(path); err == nil {
		return absolute
	}
	return path
}

func stringField(request map[string]any, key string) (string, error) {
	value, ok := request[key].(string)
	if !ok {
		return "", fmt.Errorf("missing field: %s", key)
	}
	return value, nil
}

func intField(request map[string]any, key string, fallback int) int {
	if value, ok := request[key].(float64); ok {
		return int(value)
	}
	return fallback
}

func sha256Hex(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

func splitLines(text string) []string {
	if text == "" {
		return []string{}
	}
	trimmed := strings.TrimSuffix(text, "\n")
	return strings.Split(trimmed, "\n")
}

func truncateChars(text string, max int) string {
	runes := []rune(text)
	if len(runes) <= max {
		return text
	}
	return string(runes[:max])
}

type globMatcher struct {
	re           *regexp.Regexp
	basenameOnly bool
}

func compileGlob(pattern string, basenameOnly bool) (*globMatcher, error) {
	var out strings.Builder
	out.WriteString("^")
	runes := []rune(pattern)
	for i := 0; i < len(runes); i++ {
		switch runes[i] {
		case '*':
			if i+1 < len(runes) && runes[i+1] == '*' {
				out.WriteString(".*")
				i++
			} else {
				out.WriteString("[^/]*")
			}
		case '?':
			out.WriteString("[^/]")
		case '[':
			out.WriteString("[")
			for i++; i < len(runes); i++ {
				out.WriteRune(runes[i])
				if runes[i] == ']' {
					break
				}
			}
		default:
			out.WriteString(regexp.QuoteMeta(string(runes[i])))
		}
	}
	out.WriteString("$")
	re, err := regexp.Compile(out.String())
	if err != nil {
		return nil, fmt.Errorf("invalid glob: %w", err)
	}
	return &globMatcher{re: re, basenameOnly: basenameOnly}, nil
}

// walkFiles walks files under root, skipping build/vcs directories.
func walkFiles(root string, visit func(full, relative string) bool) {
	var walk func(dir, prefix string) bool
	walk = func(dir, prefix string) bool {
		entries, err := os.ReadDir(dir)
		if err != nil {
			return true
		}
		sort.Slice(entries, func(i, j int) bool { return entries[i].Name() < entries[j].Name() })
		for _, entry := range entries {
			name := entry.Name()
			if entry.IsDir() && skipDirs[name] {
				continue
			}
			relative := name
			if prefix != "" {
				relative = prefix + "/" + name
			}
			if entry.IsDir() {
				if !walk(filepath.Join(dir, name), relative) {
					return false
				}
			} else if !visit(filepath.Join(dir, name), relative) {
				return false
			}
		}
		return true
	}
	walk(root, "")
}

func computeDiff(oldText, newText string) string {
	if oldText == newText {
		return ""
	}
	oldLines, newLines := splitLines(oldText), splitLines(newText)
	prefix := 0
	for prefix < len(oldLines) && prefix < len(newLines) && oldLines[prefix] == newLines[prefix] {
		prefix++
	}
	suffix := 0
	for suffix < len(oldLines)-prefix && suffix < len(newLines)-prefix &&
		oldLines[len(oldLines)-1-suffix] == newLines[len(newLines)-1-suffix] {
		suffix++
	}
	var out strings.Builder
	out.WriteString(fmt.Sprintf("@@ -%d,%d +%d,%d @@\n",
		prefix+1, len(oldLines)-prefix-suffix, prefix+1, len(newLines)-prefix-suffix))
	for _, line := range oldLines[prefix : len(oldLines)-suffix] {
		out.WriteString("-" + line + "\n")
	}
	for _, line := range newLines[prefix : len(newLines)-suffix] {
		out.WriteString("+" + line + "\n")
	}
	return out.String()
}
