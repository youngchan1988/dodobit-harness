///|
pub fn char_len(s : String) -> Int {
  s.length()
}

///|
pub fn char_unit(s : String, i : Int) -> Int {
  s.unsafe_charcode_at(i)
}
