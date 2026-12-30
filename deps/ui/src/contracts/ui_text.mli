val of_string : string -> (Moji.t, Moji.error) result
val of_string_lossy : string -> Moji.t
val to_string : Moji.t -> string
val of_utf8 : string -> Moji.t
type host
val leading_space_end : string -> host Moji.offset
  [@@alert unicode_unit "Host offsets differ across runtimes. Use Ui_unicode.drop_js_whitespace for text."]
val utf16_length : string -> int
val utf16_units : string -> int array
