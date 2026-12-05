// Result-time diff for write/edit presentation payloads, ported from the
// reference's local-exec.mjs computeDiff: LCS refinement on small middles,
// coarse del+add blocks otherwise; hunks carry ±3 context lines and 1-based
// before/after starts.

///|
const DIFF_CONTEXT : Int = 3

///|
const DIFF_MAX_LINES : Int = 600

///|
const DIFF_REFINE_MAX : Int = 300

///|
pub struct DiffOp {
  kind : String
  text : String
}

///|
pub struct DiffHunk {
  before_start : Int
  after_start : Int
  lines : Array[DiffOp]
}

///|
/// The wire shape: `{hunks:[{beforeStart,afterStart,lines:[{kind,text}]}],
/// additions, deletions, truncated}`.
fn diff_to_json(diff : DiffResult) -> Json {
  let hunks : Array[Json] = []
  for hunk in diff.hunks {
    let lines : Array[Json] = []
    for line in hunk.lines {
      lines.push(
        Json::object({
          "kind": Json::string(line.kind),
          "text": Json::string(line.text),
        }),
      )
    }
    hunks.push(
      Json::object({
        "beforeStart": Json::number(hunk.before_start.to_double()),
        "afterStart": Json::number(hunk.after_start.to_double()),
        "lines": Json::array(lines),
      }),
    )
  }
  Json::object({
    "hunks": Json::array(hunks),
    "additions": Json::number(diff.additions.to_double()),
    "deletions": Json::number(diff.deletions.to_double()),
    "truncated": Json::boolean(diff.truncated),
  })
}

///|
pub struct DiffResult {
  hunks : Array[DiffHunk]
  additions : Int
  deletions : Int
  truncated : Bool
}

///|
fn lcs_flags(a : Array[String], b : Array[String]) -> Array[DiffOp] {
  let n = a.length()
  let m = b.length()
  let width = m + 1
  let dp = FixedArray::make((n + 1) * width, 0)
  let mut i = n - 1
  while i >= 0 {
    let mut j = m - 1
    while j >= 0 {
      dp[i * width + j] = if a[i] == b[j] {
        dp[(i + 1) * width + j + 1] + 1
      } else if dp[(i + 1) * width + j] >= dp[i * width + j + 1] {
        dp[(i + 1) * width + j]
      } else {
        dp[i * width + j + 1]
      }
      j -= 1
    }
    i -= 1
  }
  let ops : Array[DiffOp] = []
  let mut i = 0
  let mut j = 0
  while i < n && j < m {
    if a[i] == b[j] {
      ops.push({ kind: "ctx", text: a[i] })
      i += 1
      j += 1
    } else if dp[(i + 1) * width + j] >= dp[i * width + j + 1] {
      ops.push({ kind: "del", text: a[i] })
      i += 1
    } else {
      ops.push({ kind: "add", text: b[j] })
      j += 1
    }
  }
  while i < n {
    ops.push({ kind: "del", text: a[i] })
    i += 1
  }
  while j < m {
    ops.push({ kind: "add", text: b[j] })
    j += 1
  }
  ops
}

///|
/// 1-based line numbers of ops[index] in the before/after files, given the
/// ops start at before/after line `offset + 1`.
fn diff_line_at(ops : Array[DiffOp], index : Int, offset : Int) -> (Int, Int) {
  let mut before = offset
  let mut after = offset
  for k in 0..<index {
    if ops[k].kind == "del" {
      before += 1
    } else if ops[k].kind == "add" {
      after += 1
    } else {
      before += 1
      after += 1
    }
  }
  (before, after)
}

///|
pub fn compute_diff(before : String, after : String) -> DiffResult {
  if before == after {
    return { hunks: [], additions: 0, deletions: 0, truncated: false }
  }
  let a : Array[String] = before.split("\n").collect().map(fn(v) { v.to_string() })
  let b : Array[String] = after.split("\n").collect().map(fn(v) { v.to_string() })
  let mut start = 0
  let common = a.length().min(b.length())
  while start < common && a[start] == b[start] {
    start += 1
  }
  let mut end_a = a.length()
  let mut end_b = b.length()
  while end_a > start && end_b > start && a[end_a - 1] == b[end_b - 1] {
    end_a -= 1
    end_b -= 1
  }
  let mid_a : Array[String] = []
  for k in start..<end_a {
    mid_a.push(a[k])
  }
  let mid_b : Array[String] = []
  for k in start..<end_b {
    mid_b.push(b[k])
  }
  let ops : Array[DiffOp] = if mid_a.length() <= DIFF_REFINE_MAX && mid_b.length() <= DIFF_REFINE_MAX {
    lcs_flags(mid_a, mid_b)
  } else {
    let coarse : Array[DiffOp] = []
    for text in mid_a {
      coarse.push({ kind: "del", text })
    }
    for text in mid_b {
      coarse.push({ kind: "add", text })
    }
    coarse
  }
  let additions = ops.iter().filter(fn(op) { op.kind == "add" }).count()
  let deletions = ops.iter().filter(fn(op) { op.kind == "del" }).count()
  // change clusters separated by more than 2×context context lines split
  let change_idx : Array[Int] = []
  for k in 0..<ops.length() {
    if ops[k].kind != "ctx" {
      change_idx.push(k)
    }
  }
  let clusters : Array[Array[Int]] = []
  if change_idx.length() > 0 {
    let mut cluster = [change_idx[0]]
    for k in 1..<change_idx.length() {
      if change_idx[k] - change_idx[k - 1] <= DIFF_CONTEXT * 2 + 1 {
        cluster.push(change_idx[k])
      } else {
        clusters.push(cluster)
        cluster = [change_idx[k]]
      }
    }
    clusters.push(cluster)
  }
  let hunks : Array[DiffHunk] = []
  let mut emitted = 0
  let mut truncated = false
  for idxs in clusters {
    let from = (idxs[0] - DIFF_CONTEXT).max(0)
    let to = (idxs[idxs.length() - 1] + DIFF_CONTEXT + 1).min(ops.length())
    let (line_before, line_after) = diff_line_at(ops, from, start)
    if emitted + (to - from) > DIFF_MAX_LINES {
      truncated = true
      break
    }
    let lines : Array[DiffOp] = []
    for k in from..<to {
      lines.push(ops[k])
    }
    hunks.push({ before_start: line_before, after_start: line_after, lines })
    emitted += to - from
  }
  { hunks, additions, deletions, truncated }
}
