// A compact backtracking regex engine for the grep/glob seams (the JS host
// used JS RegExp; native MoonBit has none). Supports the constructs text
// search actually uses: literals, `.`, `[classes]` (with ranges and
// negation), `^`/`$` anchors, `*`/`+`/`?` quantifiers, `{m,n}` bounds,
// alternation `|`, and groups `(...)` (non-capturing semantics). Invalid
// patterns fail at parse time so `grep` can surface "invalid pattern" the
// way the reference does.

///|
/// A parsed regex node.
priv enum RegexNode {
  Char(Char)
  Any
  Class(Array[RegexClassItem], Bool)
  Start
  End
  Group(RegexAlt)
  Concat(Array[RegexNode])
  Repeat(RegexNode, Int, Int, Bool)
  Empty
}

///|
priv enum RegexClassItem {
  Single(Char)
  Range(Char, Char)
  Digit
  Word
  Space
}

///|
priv struct RegexAlt {
  branches : Array[RegexNode]
}

///|
/// A compiled pattern.
pub struct Regex {
  priv pattern_root : RegexNode
}

///|
/// Parse a regex. Raises with a message shaped like the JS host's
/// `invalid pattern: <detail>`.
pub fn Regex::parse(pattern : StringView) -> Regex raise {
  let parser : RegexParser = { chars: pattern.iter().collect(), pos: 0 }
  let alt = parser.parse_alt()
  if parser.pos < parser.chars.length() {
    raise Failure("invalid pattern: unexpected '\{parser.chars[parser.pos]}'")
  }
  { pattern_root: Concat([node_of_alt(alt)]) }
}

///|
fn node_of_alt(alt : RegexAlt) -> RegexNode {
  if alt.branches.length() == 1 {
    alt.branches[0]
  } else {
    Group(alt)
  }
}

///|
priv struct RegexParser {
  chars : Array[Char]
  mut pos : Int
}

///|
fn RegexParser::peek(self : RegexParser) -> Char? {
  if self.pos < self.chars.length() {
    Some(self.chars[self.pos])
  } else {
    None
  }
}

///|
fn RegexParser::parse_alt(self : RegexParser) -> RegexAlt raise {
  let branches : Array[RegexNode] = []
  branches.push(self.parse_concat())
  while self.peek() == Some('|') {
    self.pos = self.pos + 1
    branches.push(self.parse_concat())
  }
  { branches, }
}

///|
fn RegexParser::parse_concat(self : RegexParser) -> RegexNode raise {
  let nodes : Array[RegexNode] = []
  while true {
    match self.peek() {
      None => break
      Some('|') => break
      Some(')') => break
      Some(ch) => {
        let atom = self.parse_atom(ch)
        let quantified = self.parse_quantifier(atom)
        nodes.push(quantified)
      }
    }
  }
  match nodes.length() {
    0 => Empty
    1 => nodes[0]
    _ => Concat(nodes)
  }
}

///|
fn RegexParser::parse_atom(self : RegexParser, ch : Char) -> RegexNode raise {
  self.pos = self.pos + 1
  match ch {
    '.' => Any
    '^' => Start
    '$' => End
    '(' => {
      // non-capturing marker "(?:" — treat as a plain group
      if self.peek() == Some('?') && self.chars.length() > self.pos + 1 && self.chars[self.pos + 1] == ':' {
        self.pos = self.pos + 2
      }
      let alt = self.parse_alt()
      match self.peek() {
        Some(')') => self.pos = self.pos + 1
        _ => raise Failure("invalid pattern: missing )")
      }
      node_of_alt(alt)
    }
    '[' => self.parse_class()
    '\\' => self.parse_escape()
    _ => Char(ch)
  }
}

///|
fn RegexParser::parse_escape(self : RegexParser) -> RegexNode raise {
  match self.peek() {
    Some('d') => {
      self.pos = self.pos + 1
      Class([Digit], false)
    }
    Some('D') => {
      self.pos = self.pos + 1
      Class([Digit], true)
    }
    Some('w') => {
      self.pos = self.pos + 1
      Class([Word], false)
    }
    Some('W') => {
      self.pos = self.pos + 1
      Class([Word], true)
    }
    Some('s') => {
      self.pos = self.pos + 1
      Class([Space], false)
    }
    Some('S') => {
      self.pos = self.pos + 1
      Class([Space], true)
    }
    Some(ch) => {
      self.pos = self.pos + 1
      Char(ch)
    }
    None => raise Failure("invalid pattern: trailing backslash")
  }
}

///|
fn RegexParser::parse_class(self : RegexParser) -> RegexNode raise {
  let items : Array[RegexClassItem] = []
  let mut negated = false
  match self.peek() {
    Some('^') => {
      negated = true
      self.pos = self.pos + 1
    }
    _ => ()
  }
  let mut first = true
  while true {
    let ch = match self.peek() {
      Some(c) => c
      None => raise Failure("invalid pattern: unterminated character class")
    }
    if ch == ']' && !first {
      self.pos = self.pos + 1
      return Class(items, negated)
    }
    first = false
    self.pos = self.pos + 1
    let low : Char = if ch == '\\' {
      match self.peek() {
        Some(esc) => {
          self.pos = self.pos + 1
          match esc {
            'd' => {
              items.push(Digit)
              continue
            }
            'w' => {
              items.push(Word)
              continue
            }
            's' => {
              items.push(Space)
              continue
            }
            e => e
          }
        }
        None => raise Failure("invalid pattern: trailing backslash in class")
      }
    } else {
      ch
    }
    // range?
    if self.peek() == Some('-') {
      // look ahead: '-' before ']' is a literal
      if self.chars.length() > self.pos + 1 && self.chars[self.pos + 1] != ']' {
        self.pos = self.pos + 1
        let high = match self.peek() {
          Some(c) => c
          None => raise Failure("invalid pattern: unterminated range")
        }
        self.pos = self.pos + 1
        items.push(Range(low, high))
        continue
      }
    }
    items.push(Single(low))
  }
  raise Failure("invalid pattern: unterminated character class")
}

///|
fn RegexParser::parse_quantifier(self : RegexParser, atom : RegexNode) -> RegexNode raise {
  match self.peek() {
    Some('*') => {
      self.pos = self.pos + 1
      self.parse_greedy(atom, 0, -1)
    }
    Some('+') => {
      self.pos = self.pos + 1
      self.parse_greedy(atom, 1, -1)
    }
    Some('?') => {
      self.pos = self.pos + 1
      self.parse_greedy(atom, 0, 1)
    }
    Some('{') => self.parse_bounds(atom)
    _ => atom
  }
}

///|
fn RegexParser::parse_greedy(self : RegexParser, atom : RegexNode, low : Int, high : Int) -> RegexNode raise {
  // lazy quantifier suffix `?`
  let greedy = match self.peek() {
    Some('?') => {
      self.pos = self.pos + 1
      false
    }
    _ => true
  }
  if low >= 0 && high >= 0 && high < low {
    raise Failure("invalid pattern: quantifier range out of order")
  }
  Repeat(atom, low, high, greedy)
}

///|
fn RegexParser::parse_number_opt(self : RegexParser) -> Int? {
  let mut value = 0
  let mut digits = 0
  while self.peek() is Some(ch) && ch >= '0' && ch <= '9' {
    value = value * 10 + ch.to_int() - '0'.to_int()
    digits = digits + 1
    self.pos = self.pos + 1
  }
  if digits == 0 {
    None
  } else {
    Some(value)
  }
}

///|
/// `{m}` / `{m,}` / `{m,n}` bounds; a malformed brace falls back to a
/// literal `{` parsed as an ordinary atom afterwards (JS semantics).
fn RegexParser::parse_bounds(self : RegexParser, atom : RegexNode) -> RegexNode raise {
  let saved = self.pos
  self.pos = saved + 1
  let low = match self.parse_number_opt() {
    Some(value) => value
    None => {
      self.pos = saved
      return atom
    }
  }
  match self.peek() {
    Some('}') => {
      self.pos = self.pos + 1
      self.parse_greedy(atom, low, low)
    }
    Some(',') => {
      self.pos = self.pos + 1
      let high : Int = match self.peek() {
        Some('}') => {
          self.pos = self.pos + 1
          -1
        }
        _ =>
          match self.parse_number_opt() {
            Some(value) =>
              match self.peek() {
                Some('}') => {
                  self.pos = self.pos + 1
                  value
                }
                _ => {
                  self.pos = saved
                  return atom
                }
              }
            None => {
              self.pos = saved
              return atom
            }
          }
      }
      self.parse_greedy(atom, low, high)
    }
    _ => {
      self.pos = saved
      atom
    }
  }
}

///|
/// Does the pattern match anywhere in `text` (JS `.test` semantics)?
pub fn Regex::matches(self : Regex, text : String) -> Bool {
  let chars = text.clamped_view().iter().collect()
  for start in 0..=chars.length() {
    if match_node(self.pattern_root, chars, start, 0, chars.length()).is_some() {
      return true
    }
  }
  false
}

///|
/// The first match end position when anchored at exactly `start`.
fn match_node(
  node : RegexNode,
  chars : Array[Char],
  start : Int,
  index : Int,
  _end : Int,
) -> Int? {
  let continuation : (Int) -> Int? = fn(pos) { Some(pos) }
  match_node_at(node, chars, start, continuation, 0)
}

///|
/// Backtracking matcher: `cont` is the rest of the pattern; returns the
/// final match end. Depth is bounded by the node tree, not the text length
/// (each continuation step consumes input).
fn match_node_at(
  node : RegexNode,
  chars : Array[Char],
  pos : Int,
  cont : (Int) -> Int?,
  depth : Int,
) -> Int? {
  if depth > 2000 {
    return None
  }
  match node {
    Empty => cont(pos)
    Char(c) =>
      if pos < chars.length() && chars[pos] == c {
        cont(pos + 1)
      } else {
        None
      }
    Any =>
      if pos < chars.length() && chars[pos] != '\n' {
        cont(pos + 1)
      } else {
        None
      }
    Class(items, negated) =>
      if pos < chars.length() && class_matches(items, negated, chars[pos]) {
        cont(pos + 1)
      } else {
        None
      }
    Start =>
      if pos == 0 {
        cont(pos)
      } else {
        None
      }
    End =>
      if pos == chars.length() {
        cont(pos)
      } else {
        None
      }
    Concat(nodes) => match_concat(nodes, 0, chars, pos, cont, depth)
    Group(alt) =>
      match_alt(alt.branches, 0, chars, pos, cont, depth + 1)
    Repeat(inner, low, high, greedy) =>
      match_repeat(inner, low, high, greedy, chars, pos, 0, cont, depth + 1)
  }
}

///|
fn match_concat(
  nodes : Array[RegexNode],
  index : Int,
  chars : Array[Char],
  pos : Int,
  cont : (Int) -> Int?,
  depth : Int,
) -> Int? {
  if index >= nodes.length() {
    return cont(pos)
  }
  match_node_at(nodes[index], chars, pos, fn(next) {
    match_concat(nodes, index + 1, chars, next, cont, depth)
  }, depth + 1)
}

///|
fn match_alt(
  branches : Array[RegexNode],
  index : Int,
  chars : Array[Char],
  pos : Int,
  cont : (Int) -> Int?,
  depth : Int,
) -> Int? {
  if index >= branches.length() {
    return None
  }
  match match_node_at(branches[index], chars, pos, cont, depth + 1) {
    Some(end) => Some(end)
    None => match_alt(branches, index + 1, chars, pos, cont, depth)
  }
}

///|
fn match_repeat(
  inner : RegexNode,
  low : Int,
  high : Int,
  greedy : Bool,
  chars : Array[Char],
  pos : Int,
  count : Int,
  cont : (Int) -> Int?,
  depth : Int,
) -> Int? {
  let can_more = high < 0 || count < high
  fn try_more() -> Int? {
    if can_more && pos < chars.length() {
      match_node_at(inner, chars, pos, fn(next) {
        if next == pos {
          // zero-width progress guard
          return None
        }
        match_repeat(inner, low, high, greedy, chars, next, count + 1, cont, depth)
      }, depth)
    } else {
      None
    }
  }
  if count < low {
    return try_more()
  }
  if greedy {
    match try_more() {
      Some(end) => Some(end)
      None => cont(pos)
    }
  } else {
    match cont(pos) {
      Some(end) => Some(end)
      None => try_more()
    }
  }
}

///|
fn class_matches(items : Array[RegexClassItem], negated : Bool, ch : Char) -> Bool {
  let mut hit = false
  for item in items {
    let matched = match item {
      Single(c) => c == ch
      Range(low, high) => ch >= low && ch <= high
      Digit => ch >= '0' && ch <= '9'
      Word =>
        (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_'
      Space => ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r'
    }
    if matched {
      hit = true
    }
  }
  if negated {
    !hit
  } else {
    hit
  }
}

///|
/// Convert a glob pattern to a Regex the way the reference's globToRegex
/// does: `**/` → `(?:.*/)?`, `**` → `.*`, `*` → `[^/]*`, `?` → `[^/]`,
/// everything else escaped literally.
pub fn glob_to_regex(pattern : String) -> Regex raise {
  let out : StringBuilder = StringBuilder::new()
  out.write_string("^")
  let bytes = pattern.to_array()
  let mut i = 0
  while i < bytes.length() {
    let ch = bytes[i]
    if ch == '*' {
      if i + 1 < bytes.length() && bytes[i + 1] == '*' {
        i += 1
        if i + 1 < bytes.length() && bytes[i + 1] == '/' {
          i += 1
          out.write_string("(?:.*/)?")
        } else {
          out.write_string(".*")
        }
      } else {
        out.write_string("[^/]*")
      }
    } else if ch == '?' {
      out.write_string("[^/]")
    } else {
      match ch {
        '.' | '+' | '^' | '$' | '{' | '}' | '(' | ')' | '|' | '[' | ']' | '\\' => {
          out.write_string("\\")
          out.write_char(ch)
        }
        c => out.write_char(c)
      }
    }
    i += 1
  }
  out.write_string("$")
  Regex::parse(out.to_string())
}
