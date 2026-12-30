(* Unicode text normalization (page-name sanity uses NFC). *)
val nfc : string -> string

(* NFKC/NFD — cljs String.prototype.normalize. Search index
   sanitize/search-normalize use NFKC + accent stripping. *)
val nfkc : string -> string
val nfd : string -> string

val lowercase : string -> string
val uppercase : string -> string

(* Project nonempty UTF-16 spans of the lowercase text onto the original.
   For highlighting only: a partial expansion covers the whole scalar. *)
val lowercase_source_range : string -> (int * int -> int * int)

(* Snippet key and projection from nonempty UTF-16 key spans to source spans. *)
val search_mapped : remove_accents:bool -> string -> string * (int * int -> int * int)

(* ECMAScript String.prototype.trim — strips WhiteSpace and
   LineTerminator code points (incl. U+00A0, U+1680, U+2000-200A,
   U+2028-2029, U+202F, U+205F, U+3000, U+FEFF), not just ASCII.
   cljs clojure.string/trim delegates to this. *)
val trim : string -> string

(* Left/right variants — cljs clojure.string/triml / trimr
   (goog.string.trimLeft/trimRight use the same WhiteSpace set). *)
val triml : string -> string
val trimr : string -> string

(* cljs clojure.string/capitalize — first char toUpperCase, rest
   toLowerCase. *)
val capitalize : string -> string

(* JS String.length / cljs (count s) — UTF-16 code units, not bytes:
   BMP code points count 1, astral 2 (surrogate pair). *)
val js_length : string -> int

(* Build once per source. Map UTF-8 scalar boundaries to String.sub
   indices, clipping positions beyond the last byte to the end. *)
val utf8_byte_to_string_index : string -> (int -> int)

(* Convert text to JavaScript UTF-16 code units, including surrogate pairs. *)
val utf16_units : string -> int array

(* Convert UTF-16 code units to text. Replace unpaired surrogates with U+FFFD. *)
val of_utf16_units : int array -> string

(* JS (subs s start end) — slices on UTF-16 code units. Native cannot
   encode a lone surrogate, so a boundary falling inside an astral
   character keeps/drops the whole character. *)
val js_sub : string -> int -> int -> string

(* Packed UTF-8 payloads and scalar-safe file / log budgets. *)
val encode_utf8 : string -> string
val decode_utf8_strict : string -> string option
val decode_utf8 : string -> string
val utf8_length : string -> int
val truncate_utf8 : ?max_units:int -> max_bytes:int -> string -> string
