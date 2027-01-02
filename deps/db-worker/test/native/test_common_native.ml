(* 1:1 translations of deps/common/test cljs unit tests.

   Sources:
   - deps/common/test/logseq/common/path_test.cljs — all deftests
     (filename is also covered under test_db_common_native)
   - deps/common/test/logseq/common/util_test.cljs —
     extract-file-extension?, escape-regex-chars, safe-subs, timestamp-ms
     (url? is covered under test_db_common_native; valid-edn-keyword?
     covered under test_db_frontend_native)
   - deps/common/test/logseq/common/config_test.cljs — all deftests
   - deps/common/test/logseq/common/graph_dir_test.cljs — all deftests
     (repo->encoded-graph-dir-name-encodes-special-characters and
     graph-name-whitespace-boundaries are covered under
     test_db_common_native)
   - deps/common/test/logseq/common/graph_registry_test.cljs — all deftests
   - deps/common/test/logseq/common/graph_test.cljs — all deftests
     (native fs via runtime/native File_sys)

   cljs deftest names are kept as OCaml test names.

   cljs type divergence: safe-subs accepts non-strings in cljs; the OCaml
   signature is string-typed so those cases are covered by construction.

   cljs (map #(str "/" %) files) for remove-hidden-files is inlined as
   List.map. *)

open Datascript
open Test_shared

(* ---------- helpers ---------- *)

(* await for non-Wire effects (File_sys calls). *)
let run_fx (t : 'a Db_worker_effect.t) : 'a =
  let result = ref None in
  Db_worker_effect.on_any t
    (fun v -> result := Some (Ok v))
    (fun e -> result := Some (Error e));
  match !result with
  | Some (Ok v) -> v
  | Some (Error e) -> raise e
  | None -> failwith "effect not resolved"

let opt_eq name (a : string option) (b : string option) = check name (a = b)

let str_list_eq name a b = check name (a = b)

(* cljs (are [x y] (= (f x) y)) *)
let are_opt name f cases =
  List.iter
    (fun (x, y) -> opt_eq (name ^ " " ^ x) (f x) (Some y))
    cases

let are_bool name f cases =
  List.iter (fun (x, y) -> check (name ^ " " ^ x) (f x = y)) cases

(* ---------- deps/common path_test.cljs ---------- *)

(* deftest filename *)
let test_filename () =
  opt_eq "filename /path/to/dir/" (Common_path.filename "/path/to/dir/") None;
  opt_eq "filename file-name"
    (Common_path.filename "/path/to/dir/file-name")
    (Some "file-name");
  opt_eq "filename dir/file-name"
    (Common_path.filename "dir/file-name")
    (Some "file-name")

(* deftest split-ext *)
let test_split_ext () =
  let cases =
    [ ("some-song.MP3", ("some-song", "mp3")); ("some-song", ("some-song", ""))
    ; ("some-file.edn.txt", ("some-file.edn", "txt")) ]
  in
  List.iter
    (fun (x, y) -> check (Printf.sprintf "split-ext %S" x) (Common_path.split_ext x = y))
    cases

(* deftest path-join *)
let test_path_join () =
  let cases =
    [ ("foo", [ "bar" ], "foo/bar")
    ; ("foo/", [ "bar" ], "foo/bar")
    ; ("", [ "foo"; "bar" ], "foo/bar") (* global dir *)
    ; ("/foo/bar//baz/asdf/quux/..", [], "/foo/bar/baz/asdf")
    ; ("assets:///foo.bar", [ "baz" ], "assets:///foo.bar/baz")
    ; ("assets:///foo.bar/", [ "baz" ], "assets:///foo.bar/baz")
    ; ("file://", [ "D:/a.txt" ], "file:///D:/a.txt")
    ; ("file://", [ "c:/x" ], "file:///c:/x")
    ; ("//NAS/MyGraph", [ "logseq/config.edn" ], "//NAS/MyGraph/logseq/config.edn")
    ]
  in
  List.iter
    (fun (base, segs, y) ->
      check
        (Printf.sprintf "path-join %S %s" base (String.concat " " segs))
        (Common_path.path_join base segs = y))
    cases

(* deftest prepend-protocol *)
let test_prepend_protocol () =
  let cases =
    [ ("/home/logseq/graph", "file:///home/logseq/graph")
    ; ("C:/Graph/pages", "file:///C:/Graph/pages")
    ; ("//NAS/MyGraph", "file://NAS/MyGraph") (* Windows UNC URL *) ]
  in
  List.iter
    (fun (p, y) ->
      check
        (Printf.sprintf "prepend-protocol %S" p)
        (Common_path.prepend_protocol "file:" p = y))
    cases

(* deftest file-url-or-path->path *)
let test_file_url_or_path_to_path () =
  are_opt "file-url-or-path->path"
    (fun s -> Some (Common_path.file_url_or_path_to_path s))
    [ ("file:///D:/a.txt", "D:/a.txt")
    ; ("file:///c:/x", "c:/x")
    ; ("file://NAS/share/x", "//nas/share/x")
    ; ("file:///D%3A/a.txt", "D:/a.txt")
    ; ("file:///home/admin/a.txt", "/home/admin/a.txt")
    ; ("/D:/a.txt", "/D:/a.txt")
    ; ("/D:\\a.txt", "/D:\\a.txt")
    ; ("/home/admin/a.txt", "/home/admin/a.txt") ]

(* deftest path-absolute *)
let test_path_absolute () =
  are_bool "absolute?" Common_path.absolute
    [ ("D:\\sources\\sources.md", true)
    ; ("/home/xxx/logseq/test.md", true)
    ; ("logseq/test.md", false)
    ; ("test.md", false)
    ; ("test", false)
    ; ("D:test.md", false) ]

(* deftest protocol-url *)
let test_protocol_url () =
  are_bool "protocol-url?" Common_path.protocol_url
    [ ("mailto:help@logseq.com", true)
    ; ("https://logseq.com", true)
    ; ("ftp://logseq.com", true)
    ; ("file:///home/xxx/logseq/test.md", true)
    ; ("assets:///home/xxx/logseq/test.md", true)
    ; ("logseq/test.md", false)
    ; ("test.md", false)
    ; ("test", false)
    ; ("D:test.md", false) ]

(* deftest invalid-or-bare-protocol-urls *)
let test_invalid_or_bare_protocol_urls () =
  (* invalid or bare protocol URLs do not crash *)
  check "url-to-path assets:// is a string"
    (String.length (Common_path.url_to_path "assets://") >= 0);
  check "url-to-path file:// is a string"
    (String.length (Common_path.url_to_path "file://") >= 0);
  check "path-join assets:// foo"
    (Common_path.path_join "assets://" [ "foo" ] = "assets:///foo");
  check "path-join file:// assets:// is a string"
    (String.length (Common_path.path_join "file://" [ "assets://" ]) >= 0);
  check "url-normalize assets:// is a string"
    (String.length (Common_path.url_normalize "assets://") >= 0)

(* js/URL .pathname percent-encoding in url-to-path — graph names with
   spaces or reserved bytes live in pfs under the encoded path. *)
let test_url_to_path_encodes_path () =
  check "url-to-path encodes space"
    (Common_path.url_to_path "memory:///rtc 2/assets"
     = "/rtc%202/assets");
  check "url-to-path encodes non-ascii utf-8"
    (Common_path.url_to_path "memory:///日本語/x" = "/%E6%97%A5%E6%9C%AC%E8%AA%9E/x");
  check "url-to-path keeps literal percent raw"
    (Common_path.url_to_path "memory:///a%b/x" = "/a%b/x");
  check "url-to-path decodes then re-encodes"
    (Common_path.url_to_path "memory:///rtc%202/assets"
     = "/rtc%202/assets");
  check "path-join on url_to_path output keeps encoding"
    (Common_path.path_join
       (Common_path.url_to_path "memory:///rtc 2/assets")
       [ "u.png" ]
     = "/rtc%202/assets/u.png")

(* ---------- deps/common util_test.cljs ---------- *)

(* deftest extract-file-extension? *)
let test_extract_file_extension () =
  let cases =
    [ ("foo.bar", Some "bar"); ("foo", None)
    ; ("foo.bar.baz", Some "baz")
    ; ("../assets/audio.mp3", Some "mp3")
    ; (* From https://www.w3.org/TR/media-frags/ *)
      ("../assets/audio.mp3?t=10,20", Some "mp3")
    ; ("../assets/audio.mp3?t=10,20#t=10", Some "mp3")
    ; ("/root/Documents/audio.mp3", Some "mp3")
    ; ("C:\\Users\\foo\\Documents\\audio.mp3", Some "mp3")
    ; ("/root/Documents/audio", None)
    ; ("/root/Documents/audio.", None)
    ; ("special/characters/aäääöüß.7z", Some "7z")
    ; ("asldk lakls .lsad", Some "lsad")
    ; ("中文asldk lakls .lsad", Some "lsad") ]
  in
  List.iter
    (fun (x, y) ->
      opt_eq (Printf.sprintf "path->file-ext %S" x)
        (Common_util.path_to_file_ext x)
        y)
    cases

(* deftest escape-regex-chars — the escaped output must be a valid regex
   that re-matches the original string. *)
let test_escape_regex_chars () =
  let cases = [ "[[page-name]]"; "end-with-backslash\\"; "\\[]{}().+*?|$^" ] in
  List.iter
    (fun x ->
      let re = Regexp.compile (Common_util.escape_regex_chars x) in
      check (Printf.sprintf "escape-regex-chars %S" x) (Regexp.test re x))
    cases

(* deftest safe-subs *)
let test_safe_subs () =
  (* behaves like subs for in-range indices *)
  are_opt "safe-subs"
    (fun args -> Some args)
    [];
  let check_subs name s start end_ y =
    check name
      (Common_util.safe_subs s start ?end_ () = y)
  in
  check_subs "safe-subs hello 1 3" "hello" 1 (Some 3) "el";
  check_subs "safe-subs hello 2" "hello" 2 None "llo";
  check_subs "safe-subs hello 0 5" "hello" 0 (Some 5) "hello";
  (* clamps out-of-range indices instead of throwing *)
  check_subs "safe-subs hello 0 99" "hello" 0 (Some 99) "hello";
  check_subs "safe-subs hello 99 99" "hello" 99 (Some 99) "";
  check_subs "safe-subs hello 99" "hello" 99 None ""
  (* cljs also exercises nil and 42 — non-string inputs; untestable in
     OCaml since safe_subs is string-typed (no crash path to assert). *)

(* deftest timestamp-ms *)
let test_timestamp_ms () =
  (* keeps positive epoch-ms numbers *)
  check "timestamp-ms epoch" (Common_util.timestamp_ms (Int64 1577934245000L) = Some 1577934245000L);
  (* reads Date.getTime — 2020-01-02T03:04:05.000Z *)
  check "timestamp-ms Date"
    (Common_util.timestamp_ms (Instant 1577934245000L) = Some 1577934245000L);
  (* treats missing and non-positive values as absent *)
  List.iter
    (fun v -> check "timestamp-ms absent" (Common_util.timestamp_ms v = None))
    [ Nil; Int64 0L; Int64 (-1L); Instant 0L;
      String "2020-01-02T03:04:05.000Z"; Float Float.nan ]

(* Focused edge coverage for shared helpers used by query/input handling. *)
let test_string_search_edges () =
  check "str-index-of empty pattern"
    (Common_util.str_index_of "abc" "" = Some 0);
  check "str-index-of first occurrence"
    (Common_util.str_index_of "abcabc" "bc" = Some 1);
  check "str-last-index-of last occurrence"
    (Common_util.str_last_index_of "abcabc" "bc" = Some 4);
  check "str-last-index-of missing"
    (Common_util.str_last_index_of "abc" "z" = None)

let test_parse_float_exponent_boundary () =
  check "parse-float exponent stops before trailing fraction"
    (Common_util.parse_float "1e2.5" = Some 100.);
  check "parse-float signed exponent prefix"
    (Common_util.parse_float "1e+2x" = Some 100.);
  check "parse-float exponent marker without digits"
    (Common_util.parse_float "1e+" = Some 1.)

let test_js_number_of_string_infinity () =
  check "js-number Infinity"
    (Common_util.js_number_of_string "Infinity" = Some Float.infinity);
  check "js-number signed Infinity"
    (Common_util.js_number_of_string "+Infinity" = Some Float.infinity
     && Common_util.js_number_of_string "-Infinity" = Some Float.neg_infinity)

let test_js_string_of_float_small_numbers () =
  check "js-string-of-float thousandth"
    (Common_util.js_string_of_float 0.001 = "0.001");
  check "js-string-of-float negative hundredth"
    (Common_util.js_string_of_float (-0.01) = "-0.01")

let test_protect_runs_finally_on_exception () =
  let finally_ran = ref false in
  let raised =
    try
      ignore
        (Common_util.protect
           ~finally:(fun () -> finally_ran := true)
           (fun () -> raise Exit));
      false
    with Exit -> true
  in
  check "protect reraises work exception" raised;
  check "protect runs finally on exception" !finally_ran

let test_page_ref_edges () =
  check "page-ref shortest names"
    (Page_ref.is_page_ref "[[]]" && Page_ref.is_page_ref "[[a]]");
  check "page-ref rejects missing outer brackets"
    (not (Page_ref.is_page_ref "[a]]"));
  check "markdown page ref scans before trailing file target"
    (Page_ref.markdown_page_ref_name "[label](file:x)" = Some "label");
  check "markdown page ref uses the last file boundary"
    (Page_ref.markdown_page_ref_name "[a](file:b](file:c)" = Some "a](file:b");
  check "get-page-name strips bracket page ref"
    (Page_ref.get_page_name "[[Page Name]]" = Some "Page Name")

let test_date_time_edges () =
  List.iter
    (fun (year, month, expected) ->
      check
        (Printf.sprintf "days-in-month %d-%02d" year month)
        (Date_time_util.days_in_month year month = expected))
    [ (2023, 1, 31); (2023, 2, 28); (2024, 2, 29); (2100, 2, 28)
    ; (2000, 2, 29); (2023, 4, 30); (2023, 6, 30); (2023, 9, 30)
    ; (2023, 11, 30); (2023, 12, 31) ];
  check "epoch-ms-of-iso parses UTC instant"
    (Date_time_util.epoch_ms_of_iso "2024-01-02T03:04:05.123Z"
     = Some 1704164645123L);
  check "epoch-ms-of-iso rejects malformed time separators"
    (Date_time_util.epoch_ms_of_iso "2024-01-02T03-04-05Z" = None);
  check "js-date-parse ignores an invalid numeric timezone"
    (Date_time_util.js_date_parse "2024-01-02 03:04+bad"
     = Date_time_util.js_date_parse "2024-01-02 03:04");
  check "journal formatter year precision is bounded"
    (Date_time_util.date_of_formatter "yyyy-MM-dd" "123456789-01-02" = None);
  check "int-to-journal-title formats month and day"
    (Date_time_util.int_to_journal_title 20240203 "yyyy-MM-dd" = "2024-02-03")

let test_string_scan_edges () =
  check "string-scan empty pattern starts at zero"
    (String_scan.index_of "abc" "" = Some 0
     && String_scan.contains "abc" "");
  check "string-scan prefix and suffix boundaries"
    (String_scan.starts_with "abc" "ab"
     && String_scan.ends_with "abc" "bc"
     && not (String_scan.ends_with "abc" "abcd"));
  let pattern = String.concat "" (List.init 8 (fun _ -> "aaba")) in
  let text = String.make 260 'x' ^ pattern in
  check "string-scan KMP finds a long trailing pattern"
    (String_scan.index_of text pattern = Some 260
     && String_scan.contains text pattern);
  check "string-scan KMP rejects an absent long pattern"
    (String_scan.index_of text (pattern ^ "z") = None);
  let reference_index text pattern =
    let text_len = String.length text and pattern_len = String.length pattern in
    if pattern_len = 0 then Some 0
    else
      let rec scan index =
        if index + pattern_len > text_len then None
        else if String.sub text index pattern_len = pattern then Some index
        else scan (index + 1)
      in
      scan 0
  in
  let repeat count piece = String.concat "" (List.init count (fun _ -> piece)) in
  let patterns =
    [ repeat 8 "aaba"; repeat 8 "aaab"; repeat 16 "ab"; repeat 10 "abcab"
    ; repeat 8 "xyzzy" ]
  in
  List.iter
    (fun pattern ->
      let prefix = String.make 260 'x' in
      let almost =
        prefix ^ String.sub pattern 0 (String.length pattern - 1) ^ "z"
      in
      List.iter
        (fun text ->
          check "string-scan KMP agrees with a naive first-match scan"
            (String_scan.index_of text pattern = reference_index text pattern))
        [ prefix ^ pattern; almost ^ pattern; almost ])
    patterns

let test_db_order_fractional_keys () =
  let open Db_order in
  let key a b = generate_key_between a b in
  check "db-order canonical empty key"
    (key None None = "a0");
  check "db-order canonical neighbor keys"
    (key None (Some "a0") = "Zz"
     && key (Some "a0") None = "a1"
     && key (Some "a0") (Some "a1") = "a0V");
  List.iter
    (fun (a, b, expected) ->
      check ("db-order upstream key vector " ^ expected)
        (key a b = expected))
    [ (None, Some "Zz", "Zy")
    ; (Some "a1", None, "a2")
    ; (Some "a1", Some "a2", "a1V")
    ; (Some "a0V", Some "a1", "a0l")
    ; (Some "Zz", Some "a0", "ZzV")
    ; (Some "Zz", Some "a1", "a0")
    ; (None, Some "Y00", "Xzzz")
    ; (Some "bzz", None, "c000")
    ; (Some "a0", Some "a0V", "a0G")
    ; (Some "a0", Some "a0G", "a08")
    ; (Some "b125", Some "b129", "b127")
    ; (Some "a0", Some "a1V", "a1")
    ; (Some "Zz", Some "a01", "a0")
    ; (None, Some "a0V", "a0G")
    ; (None, Some "b999", "b995")
    ; (Some "Yzz", None, "Z0")
    ; (None, Some "b00", "az")
    ; (Some "a0A", Some "a0B", "a0AV")
    ; (Some "a0V", Some "a0W", "a0VV")
    ; ( Some "zzzzzzzzzzzzzzzzzzzzzzzzzzz", None
      , "zzzzzzzzzzzzzzzzzzzzzzzzzzzV" ) ];
  let rejects key =
    try
      ignore (generate_key_between (Some key) None);
      false
    with Invalid_argument _ -> true
  in
  check "db-order rejects reserved and trailing-zero keys"
    (rejects ("A" ^ String.make 26 '0') && rejects "a0V0");
  let keys =
    generate_n_keys_between (Some "a0") (Some "a1") 5
  in
  check "appending keys crosses digit boundaries in order"
    (generate_n_keys_between (Some "ay") None 4 = [ "az"; "b00"; "b01"; "b02" ]);
  check "db-order multi-key generation is balanced, ordered and bounded"
    (keys = [ "a08"; "a0G"; "a0V"; "a0d"; "a0l" ]
     && List.sort_uniq String.compare keys = keys
     && List.for_all
          (fun k -> String.compare "a0" k < 0 && String.compare k "a1" < 0)
          keys)

let test_worker_text_utf16_cursor_edges () =
  check "utf16 scalar width combines a surrogate pair"
    (Worker_text.scalar_width [| 0xD83D; 0xDE00 |] 0 = 2
     && Worker_text.scalar_width [| 0xD83D; 0xDE00 |] 1 = 1
     && Worker_text.scalar_width [| Char.code 'a' |] 0 = 1);
  let cursor = Worker_text.make_unit_cursor "😀" in
  check "utf16 cursor counts both units of an astral scalar"
    (Worker_text.next_unit cursor = 0xD83D
     && Worker_text.next_unit cursor = 0xDE00
     && Worker_text.next_unit cursor = -1
     && cursor.units_read = 2)

let test_worker_util_base64url_edges () =
  check "base64url decodes canonical unpadded input"
    (Worker_util.decode_base64url "TWFu" = "Man"
     && Worker_util.decode_base64url "-_--" = "\251\255\190");
  check "base64url ignores optional padding"
    (Worker_util.decode_base64url "TQ" = "M"
     && Worker_util.decode_base64url "TQ==" = "M"
     && Worker_util.decode_base64url "TWE=" = "Ma")

(* ---------- deps/common config_test.cljs ---------- *)

(* deftest remove-hidden-files *)
let test_remove_hidden_files () =
  let files =
    [ "pages/foo.md"; "pages/bar.md"; "script/README.md"; "script/config.edn"
    ; "dev/README.md"; "dev/config.edn" ]
  in
  let config =
    [ ("hidden", Vector [ String "script"; String "/dev" ]) ]
  in
  (* Removes hidden relative files *)
  str_list_eq "remove-hidden-files relative"
    (Common_config.remove_hidden_files files config Fun.id)
    [ "pages/foo.md"; "pages/bar.md" ];
  (* Removes hidden files if they start with '/' *)
  let slashed = List.map (fun f -> "/" ^ f) files in
  str_list_eq "remove-hidden-files slashed"
    (Common_config.remove_hidden_files slashed config Fun.id)
    [ "/pages/foo.md"; "/pages/bar.md" ]

(* deftest local-relative-asset? *)
let test_local_relative_asset () =
  are_bool "local-relative-asset?" Common_config.local_relative_asset
    [ ("assets/test.png", true)
    ; ("../assets/test.png", true)
    ; ("./assets/test.png", true)
    ; ("assets://", false)
    ; ("assets://test.png", false)
    ; ("http://assets/test.png", false)
    ; ("file://assets/test.png", false)
    ; (* Windows backslash paths *)
      ("assets\\test.png", true) ]

(* Valid EDN character literals may use delimiter characters; config import
   relies on the worker parser accepting them. *)
let test_edn_delimiter_character_literal () =
  check "EDN delimiter character literal"
    (try ignore (Edn_parser.of_edn_string "{:a \\;}"); true
     with Edn_parser.Parse_error _ -> false)

(* deftest graph-repo-names-trim-surrounding-whitespace *)
let test_graph_repo_names_trim () =
  List.iter
    (fun repo ->
      check (Printf.sprintf "strip-leading-db-version-prefix %S" repo)
        (Common_config.strip_leading_db_version_prefix repo = "demo");
      opt_eq (Printf.sprintf "canonicalize-db-version-repo %S" repo)
        (Common_config.canonicalize_db_version_repo repo)
        (Some "logseq_db_demo"))
    [ "  demo  "; "  logseq_db_demo  "; "logseq_db_ demo " ];
  opt_eq "canonicalize-db-version-repo blank"
    (Common_config.canonicalize_db_version_repo "   ") None

(* ---------- deps/common graph_dir_test.cljs ---------- *)

(* deftest repo->graph-dir-key-strips-db-prefix *)
let test_repo_to_graph_dir_key_strips () =
  (* db-prefixed repo is mapped to prefix-free graph dir key *)
  opt_eq "repo->graph-dir-key" (Graph_dir.repo_to_graph_dir_key "logseq_db_demo")
    (Some "demo")

(* deftest repo->graph-dir-key-keeps-prefix-free-name *)
let test_repo_to_graph_dir_key_keeps () =
  (* prefix-free repo remains unchanged *)
  opt_eq "repo->graph-dir-key" (Graph_dir.repo_to_graph_dir_key "demo")
    (Some "demo")

(* deftest decode-graph-dir-name-decodes-only-canonical-encoded-names *)
let test_decode_graph_dir_name () =
  (* encoded graph dirs decode back to the logical graph dir key *)
  opt_eq "decode foo~2Fbar"
    (Graph_dir.decode_graph_dir_name "foo~2Fbar")
    (Some "foo/bar");
  (* legacy graph-dir encodings are not accepted *)
  opt_eq "decode foo++bar" (Graph_dir.decode_graph_dir_name "foo++bar") None;
  opt_eq "decode a+3A+b" (Graph_dir.decode_graph_dir_name "a+3A+b") None

(* deftest decode-legacy-graph-dir-name-derives-only-legacy-compatible-names *)
let test_decode_legacy_graph_dir_name () =
  (* legacy token encoding decodes into graph name *)
  opt_eq "legacy foo++bar"
    (Graph_dir.decode_legacy_graph_dir_name "foo++bar")
    (Some "foo/bar");
  opt_eq "legacy a+3A+b"
    (Graph_dir.decode_legacy_graph_dir_name "a+3A+b")
    (Some "a:b");
  (* legacy uri-encoded names decode when valid *)
  opt_eq "legacy space%20name"
    (Graph_dir.decode_legacy_graph_dir_name "space%20name")
    (Some "space name");
  (* invalid or canonical names are ignored *)
  opt_eq "legacy foo~2Fbar"
    (Graph_dir.decode_legacy_graph_dir_name "foo~2Fbar") None;
  opt_eq "legacy bad%ZZname"
    (Graph_dir.decode_legacy_graph_dir_name "bad%ZZname") None

(* ---------- deps/common graph_registry_test.cljs ---------- *)

(* cljs map literals as Wire.t *)
let wire_map kvs = Wire.Map (List.map (fun (k, v) -> (Wire.Keyword k, v)) kvs)
let wire_get_kw (k : string) (w : Wire.t) : Wire.t option = Wire.get k w

(* deftest registry-normalizes-graph-name-whitespace *)
let test_registry_normalizes_graph_name_whitespace () =
  let entries =
    Graph_registry.upsert_entry []
      (wire_map
         [ ("graph-id", Wire.String "graph-id")
         ; ("repo", Wire.String " logseq_db_space name ")
         ; ("graph-name", Wire.String " space name ") ])
  in
  (match entries with
   | [ entry ] ->
       check "repo trimmed"
         (wire_get_kw "repo" entry = Some (Wire.String "logseq_db_space name"));
       check "graph-name trimmed"
         (wire_get_kw "graph-name" entry = Some (Wire.String "space name"));
       List.iter
         (fun identifier ->
           match
             Graph_registry.resolve_target entries ~graph_id:None
               ~graph_identifier:(Some identifier)
           with
           | Some e ->
               check (Printf.sprintf "resolve-target %S" identifier)
                 (wire_get_kw "graph-id" e = Some (Wire.String "graph-id"))
           | None ->
               check (Printf.sprintf "resolve-target %S" identifier) false)
         [ " space name "; " logseq_db_space name "; "logseq_db_ space name " ]
   | _ -> check "upsert-entry returns one entry" false)

(* ---------- root_dir path_resolve ----------

   node-path/resolve parity, including Windows drive-letter and UNC
   inputs that reach the daemon on win32 (JS daemon fallback). *)

let test_path_resolve () =
  List.iter
    (fun (input, want) ->
      check (Printf.sprintf "path-resolve %S" input)
        (Root_dir.path_resolve input = want))
    [ ("/tmp/x", "/tmp/x")
    ; ("/tmp/x/../y", "/tmp/y")
    ; ("/a//b/./c", "/a/b/c")
    ; ("C:\\tmp\\sg-abc", "C:/tmp/sg-abc")
    ; ("C:/tmp/sg-abc", "C:/tmp/sg-abc")
    ; ("C:\\", "C:/")
    ; ("C:/a/../b", "C:/b")
    ; ("C:/a/../..", "C:/")
    ; ("\\\\server\\share\\x", "//server/share/x") ]

(* ---------- deps/common graph_test.cljs ----------

   The cljs tests write a fixture under tmp/ via fs; the OCaml port uses
   the same layout under a per-run directory in cwd. *)

let test_tmp_root = "tmp/test-common-graph"

let rec mkdir_p_dir path =
  if not (Sys.file_exists path) then begin
    (match Filename.dirname path with
     | "." -> ()
     | parent when parent <> path -> mkdir_p_dir parent
     | _ -> ());
    Unix.mkdir path 0o755
  end

let write_file path contents =
  mkdir_p_dir (Filename.dirname path);
  let oc = open_out_bin path in
  output_string oc contents;
  close_out oc

let create_logseq_graph dir =
  mkdir_p_dir (Filename.concat dir "logseq");
  mkdir_p_dir (Filename.concat dir "journals");
  mkdir_p_dir (Filename.concat dir "pages")

let reset_tmp_root () =
  if Sys.file_exists test_tmp_root then
    ignore (run_fx (File_sys.remove test_tmp_root));
  mkdir_p_dir test_tmp_root

(* deftest get-files *)
let test_get_files () =
  reset_tmp_root ();
  let dir = test_tmp_root ^ "/test-graph" in
  create_logseq_graph dir;
  (* Create files that are recognized *)
  write_file (dir ^ "/pages/foo.md") "";
  write_file (dir ^ "/journals/2023_05_09.md") "";
  mkdir_p_dir (dir ^ "/mirror/markdown-notes");
  mkdir_p_dir (dir ^ "/mirror/markdown2");
  write_file (dir ^ "/mirror/markdown-notes/foo.md") "";
  write_file (dir ^ "/mirror/markdown2/foo.md") "";
  (* Create files that are ignored *)
  mkdir_p_dir (dir ^ "/logseq/bak");
  mkdir_p_dir (dir ^ "/mirror/markdown/pages");
  write_file (dir ^ "/logseq/bak/baz.md") "";
  write_file (dir ^ "/logseq/.gitignore") "";
  write_file (dir ^ "/mirror/markdown/pages/foo.md") "";
  let files = run_fx (Common_graph.get_files dir) in
  (* cljs asserts a fixed vector, but the order is readdir order, not
     sorted — compare as sorted lists so the assertion stays the full
     file set without depending on filesystem entry order. *)
  str_list_eq "get-files"
    (List.sort String.compare files)
    (List.sort String.compare
       [ dir ^ "/journals/2023_05_09.md"
       ; dir ^ "/mirror/markdown-notes/foo.md"
       ; dir ^ "/mirror/markdown2/foo.md"
       ; dir ^ "/pages/foo.md" ])

(* deftest ignored-markdown-mirror-path-honors-directory-boundary-test *)
let test_ignored_markdown_mirror_path () =
  let dir = test_tmp_root ^ "/test-graph" in
  check "ignored mirror/markdown"
    (Common_graph.ignored_path dir (dir ^ "/mirror/markdown"));
  check "ignored mirror/markdown/pages/foo.md"
    (Common_graph.ignored_path dir (dir ^ "/mirror/markdown/pages/foo.md"));
  check "not ignored mirror/markdown-notes/foo.md"
    (not
       (Common_graph.ignored_path dir
          (dir ^ "/mirror/markdown-notes/foo.md")));
  check "not ignored mirror/markdown2/foo.md"
    (not (Common_graph.ignored_path dir (dir ^ "/mirror/markdown2/foo.md")))

(* ---------- common_version ---------- *)

let test_version_defaults_and_env_override () =
  let prev_time_env = Sys.getenv_opt "LOGSEQ_BUILD_TIME" in
  let prev_rev_env = Sys.getenv_opt "LOGSEQ_BUILD_REVISION" in
  Unix.putenv "LOGSEQ_BUILD_TIME" "";
  Unix.putenv "LOGSEQ_BUILD_REVISION" "";
  let prev_default_time = Common_version.build_time () in
  let prev_default_rev = Common_version.revision () in
  Fun.protect
    ~finally:(fun () ->
      Common_version.set_defaults ~build_time:prev_default_time
        ~revision:prev_default_rev;
      Unix.putenv "LOGSEQ_BUILD_TIME" (Option.value prev_time_env ~default:"");
      Unix.putenv "LOGSEQ_BUILD_REVISION" (Option.value prev_rev_env ~default:""))
    (fun () ->
      Common_version.set_defaults ~build_time:"2026-12-25T00:00:00Z"
        ~revision:"v2.0.4-0-g1234567";
      check "embedded default build_time"
        (Common_version.build_time () = "2026-12-25T00:00:00Z");
      check "embedded default revision"
        (Common_version.revision () = "v2.0.4-0-g1234567");
      check "format_version uses defaults"
        (Common_version.format_version ()
         = "Build time: 2026-12-25T00:00:00Z\nRevision: v2.0.4-0-g1234567");
      Common_version.set_defaults ~build_time:"" ~revision:"";
      check "empty set_defaults preserves existing values"
        (Common_version.revision () = "v2.0.4-0-g1234567"
         && Common_version.build_time () = "2026-12-25T00:00:00Z");
      Unix.putenv "LOGSEQ_BUILD_TIME" "2026-12-26T01:02:03Z";
      Unix.putenv "LOGSEQ_BUILD_REVISION" "override-sha";
      check "env overrides build_time"
        (Common_version.build_time () = "2026-12-26T01:02:03Z");
      check "env overrides revision"
        (Common_version.revision () = "override-sha"))

(* ---------- suite ---------- *)

let () =
  Alcotest.run "common"
    [ ( "path_test"
      , [ Alcotest.test_case "filename" `Quick test_filename
        ; Alcotest.test_case "split-ext" `Quick test_split_ext
        ; Alcotest.test_case "path-join" `Quick test_path_join
        ; Alcotest.test_case "prepend-protocol" `Quick test_prepend_protocol
        ; Alcotest.test_case "file-url-or-path->path" `Quick
            test_file_url_or_path_to_path
        ; Alcotest.test_case "path-absolute" `Quick test_path_absolute
        ; Alcotest.test_case "protocol-url" `Quick test_protocol_url
        ; Alcotest.test_case "invalid-or-bare-protocol-urls" `Quick
            test_invalid_or_bare_protocol_urls
        ; Alcotest.test_case "url-to-path-encodes-path" `Quick
            test_url_to_path_encodes_path ] )
    ; ( "util_test"
      , [ Alcotest.test_case "extract-file-extension?" `Quick
            test_extract_file_extension
        ; Alcotest.test_case "escape-regex-chars" `Quick
            test_escape_regex_chars
        ; Alcotest.test_case "safe-subs" `Quick test_safe_subs
        ; Alcotest.test_case "timestamp-ms" `Quick test_timestamp_ms
        ; Alcotest.test_case "string-search-edges" `Quick test_string_search_edges
        ; Alcotest.test_case "parse-float-exponent-boundary" `Quick
            test_parse_float_exponent_boundary
        ; Alcotest.test_case "js-number-of-string-infinity" `Quick
            test_js_number_of_string_infinity
        ; Alcotest.test_case "js-string-of-float-small-numbers" `Quick
            test_js_string_of_float_small_numbers
        ; Alcotest.test_case "protect-runs-finally-on-exception" `Quick
            test_protect_runs_finally_on_exception
        ; Alcotest.test_case "page-ref-edges" `Quick test_page_ref_edges
        ; Alcotest.test_case "date-time-edges" `Quick test_date_time_edges
        ; Alcotest.test_case "string-scan-edges" `Quick test_string_scan_edges
        ; Alcotest.test_case "db-order-fractional-keys" `Quick
            test_db_order_fractional_keys
        ; Alcotest.test_case "worker-text-utf16-cursor-edges" `Quick
            test_worker_text_utf16_cursor_edges
        ; Alcotest.test_case "worker-util-base64url-edges" `Quick
            test_worker_util_base64url_edges ] )
    ; ( "config_test"
      , [ Alcotest.test_case "remove-hidden-files" `Quick
            test_remove_hidden_files
        ; Alcotest.test_case "local-relative-asset?" `Quick
            test_local_relative_asset
        ; Alcotest.test_case "edn-delimiter-character-literal" `Quick
            test_edn_delimiter_character_literal
        ; Alcotest.test_case "graph-repo-names-trim-surrounding-whitespace"
            `Quick test_graph_repo_names_trim ] )
    ; ( "graph_dir_test"
      , [ Alcotest.test_case "repo->graph-dir-key-strips-db-prefix" `Quick
            test_repo_to_graph_dir_key_strips
        ; Alcotest.test_case "repo->graph-dir-key-keeps-prefix-free-name"
            `Quick test_repo_to_graph_dir_key_keeps
        ; Alcotest.test_case
            "decode-graph-dir-name-decodes-only-canonical-encoded-names"
            `Quick test_decode_graph_dir_name
        ; Alcotest.test_case
            "decode-legacy-graph-dir-name-derives-only-legacy-compatible-names"
            `Quick test_decode_legacy_graph_dir_name ] )
    ; ( "graph_registry_test"
      , [ Alcotest.test_case "registry-normalizes-graph-name-whitespace"
            `Quick test_registry_normalizes_graph_name_whitespace ] )
    ; ( "root_dir_test"
      , [ Alcotest.test_case "path-resolve" `Quick test_path_resolve ] )
    ; ( "graph_test"
      , [ Alcotest.test_case "get-files" `Quick test_get_files
        ; Alcotest.test_case
            "ignored-markdown-mirror-path-honors-directory-boundary-test"
            `Quick test_ignored_markdown_mirror_path ] )
    ; ( "version_test"
      , [ Alcotest.test_case "defaults-and-env-override" `Quick
            test_version_defaults_and_env_override ] ) ]
