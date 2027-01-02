let unicode_sample =
  let dir = Option.get [%mel.node __dirname] in
  let path = Node.Path.resolve dir "../../../../../../../test/fixtures/unicode.json" in
  let samples = Json.parse (Node.Fs.readFileAsUtf8Sync path) in
  fun key -> Wire.get_exn key samples |> Wire.as_string |> Option.get

(* Melange/node smoke tests mirroring test_worker_native. *)


external process_env : Js.Json.t Js.Dict.t = "env" [@@mel.scope "process"]

let set_env name value = Js.Dict.set process_env name (Js.Json.string value)

external tmpdir : unit -> string = "tmpdir" [@@mel.module "os"]

external mkdtemp : string -> string = "mkdtempSync" [@@mel.module "fs"]

external rm_sync : string -> < recursive : bool ; force : bool > Js.t -> unit = "rmSync"
  [@@mel.module "fs"]

let cleanup_dir directory =
  if Node.Fs.existsSync directory then
    rm_sync directory [%mel.obj { recursive = true; force = true }]

(* The node runtime deliberately uses synchronous fs calls. These narrow
   test hooks rebind the corresponding fs methods only for the duration of
   a fault-injection test; no asynchronous production seam is required. *)
module Fs_hook = struct
  type fs

  external fs : fs = "fs" [@@mel.module]

  external rename_sync : fs -> (string -> string -> unit [@u]) = "renameSync"
    [@@mel.get]

  external set_rename_sync : fs -> (string -> string -> unit [@u]) -> unit
    = "renameSync" [@@mel.set]

  external read_file_sync : fs -> (string -> string -> string [@u]) = "readFileSync"
    [@@mel.get]

  external set_read_file_sync
    : fs -> (string -> string -> string [@u]) -> unit = "readFileSync"
    [@@mel.set]
end

let outcome_of_task task =
  Db_worker_effect.catch
    (Db_worker_effect.map (fun () -> None) task)
    (fun exn -> Db_worker_effect.pure (Some exn))

let promise_of_task t =
  Js.Promise.make (fun ~resolve ~reject ->
      Db_worker_effect.on_any t (fun v -> resolve v [@u]) (fun e -> reject e [@u]))

external promise_finally : 'a Js.Promise.t -> (unit -> unit [@u]) -> 'a Js.Promise.t
  = "finally" [@@mel.send]

external browser_process : 'a Js.Undefined.t = "process" [@@mel.scope "globalThis"]
external browser_global : 'a = "globalThis"
external set_browser_process : 'a -> 'b Js.Undefined.t -> unit = "process" [@@mel.set]
external browser_pfs : 'a Js.Undefined.t = "pfs" [@@mel.scope "globalThis"]
external set_browser_pfs : 'a -> 'b Js.Undefined.t -> unit = "pfs" [@@mel.set]
external browser_self : 'a Js.Undefined.t = "self" [@@mel.scope "globalThis"]
external set_browser_self : 'a -> 'b Js.Undefined.t -> unit = "self" [@@mel.set]
external browser_location : 'a Js.Undefined.t = "location" [@@mel.scope "globalThis"]
external set_browser_location : 'a -> 'b Js.Undefined.t -> unit = "location" [@@mel.set]

external buffer_utf8_length : string -> int = "byteLength" [@@mel.scope "Buffer"]

external url_can_parse : string -> bool = "canParse" [@@mel.scope "URL"]

type navigator_object

external navigator_global : navigator_object = "navigator"
  [@@mel.scope "globalThis"]

external navigator_locks : navigator_object -> Js.Json.t Js.Undefined.t = "locks"
  [@@mel.get]

external set_navigator_locks : navigator_object -> 'a -> unit = "locks"
  [@@mel.set]

let lock_request
  : string -> Js.Json.t -> (Js.Json.t -> unit Js.Promise.t [@u])
    -> unit Js.Promise.t [@u]
  = fun [@u] _name _options callback -> callback Js.Json.null [@u]

let lock_query () =
  Js.Promise.resolve [%mel.obj { held = [||]; pending = [||] }]

(* Node has no Web Locks implementation. Browser-runtime tests only need
   immediate exclusive ownership; production still requires the real API. *)
let install_browser_locks_stub () =
  match Js.Undefined.toOption (navigator_locks navigator_global) with
  | Some _ -> ()
  | None ->
      set_navigator_locks navigator_global
        [%mel.obj { request = lock_request; query = lock_query }]

let () = install_browser_locks_stub ()

let repeat_text n s = String.concat "" (List.init n (fun _ -> s))

let archive_digest title =
  Db_sync_checksum.checksum_of_state
    (Db_sync_checksum.digest_string
       (Db_sync_checksum.fnv_offset, Db_sync_checksum.djb_offset)
       title)

let archive_digest_suffix path =
  let len = String.length path in
  if len >= 22 && String.sub path (len - 22) 3 = "%2D" then
    String.sub path (len - 19) 16
  else ""

let archive_page_component path =
  let prefix = "pages/" in
  String.sub path (String.length prefix) (String.length path - String.length prefix)

let () =
  Fest.test "bounded tool reads charge UTF-8 bytes for complete rows" (fun () ->
    let open Datascript in
    let uuid = "10000000-0000-4000-8000-000000000001" in
    let read operation title =
      let conn = conn_from_db (empty_db ~schema:(Db_schema.schema ()) ()) in
      ignore (transact_conn conn
        [Entity { db_id = Some (Entity_id 1);
                  attrs = ["block/uuid", One_value (Uuid uuid);
                           "block/title", One_value (String title)] }]);
      let selector = if operation = "inspect" then Wire.Array [Wire.Uuid uuid] else Wire.Uuid uuid in
      match Endpoint_cli.agent_read (Conn.db conn) Wire.Nil operation selector with
      | Wire.Array [_; status; Wire.Array rows] -> status, List.length rows
      | _ -> failwith "Unexpected tool read response"
    in
    List.iter (fun (op, overhead) ->
      let suffix = (unicode_sample "han_grin") in
      let exact = String.make (65_000 - overhead - buffer_utf8_length suffix) 'a' ^ suffix in
      Fest.deep_equal (read op exact) (Wire.Nil, 1) Fest.expect;
      Fest.deep_equal (read op (exact ^ "x")) (Wire.String "bytes", 0) Fest.expect;
      Fest.deep_equal (read op (String.make 1_000_000 'a')) (Wire.String "bytes", 0) Fest.expect)
      ["getBlock", 96; "inspect", 128]);

  Fest.test "Transit text and packed snapshot bytes retain the same characters" (fun () ->
    let text = ((unicode_sample "pound_han") ^ {js|😀|js}) in
    let rows = Wire.Array [Wire.String text] in
    let json = Transit_codec.to_string rows in
    Fest.deep_equal (Transit_codec.of_string json) rows Fest.expect;
    Fest.deep_equal (Db_sync_snapshot.decode_rows (Db_sync_snapshot.encode_rows rows))
      [Wire.String text] Fest.expect;
    let payload = Buffer.create 32 in
    List.iter (fun cp -> Buffer.add_utf_8_uchar payload (Uchar.of_int cp))
      [0x5b; 0x22; 0xc2; 0xa3; 0x4e2d; 0x1f600; 0x22; 0x5d];
    let header = "\000\000\000" ^ String.make 1 (Char.chr (Buffer.length payload)) in
    let state = Db_sync_snapshot.framed_state () in
    let frame = header ^ Buffer.contents payload in
    let encoded = Sync_upload.encode_snapshot_rows [Wire.String text] in
    Fest.equal (Sync_upload.frame_bytes encoded) frame Fest.expect;
    let split = 11 in (* After the first UTF-8 byte of the CJK scalar. *)
    Fest.deep_equal (Db_sync_snapshot.parse_framed_chunk state (String.sub frame 0 split))
      [] Fest.expect;
    Fest.deep_equal
      (Db_sync_snapshot.parse_framed_chunk state (String.sub frame split (String.length frame - split)))
      [Wire.String text] Fest.expect);
  Fest.test "escaped JSON and EDN strings decode to text" (fun () ->
    let escaped = {|"\u4e2d\ud83d\ude00"|} in
    let text = (unicode_sample "han_grin") in
    Fest.deep_equal (Json_codec.parse escaped) (Wire.String text) Fest.expect;
    Fest.equal (Edn_parser.to_edn_string (Edn_parser.of_edn_string escaped))
      ("\"" ^ text ^ "\"") Fest.expect);
  Fest.test "mirror names stop at a whole Unicode scalar" (fun () ->
    let fit = String.make 158 'a' ^ {js|😀|js} in
    let split = String.make 159 'a' in
    Fest.deep_equal (Markdown_mirror.normalize_file_stem fit) (Some fit) Fest.expect;
    Fest.deep_equal (Markdown_mirror.normalize_file_stem (split ^ {js|😀|js})) (Some split) Fest.expect);
  Fest.test "utf8_length matches Node Buffer.byteLength" (fun () ->
    let lone_high = Js.String.fromCharCode 0xd800 in
    let lone_low = Js.String.fromCharCode 0xdc00 in
    List.iter
      (fun text ->
         Fest.equal (Unicode.utf8_length text) (buffer_utf8_length text) Fest.expect)
      [ ""; "ascii"; {js|中|js}; {js|😀|js} ^ "x"; lone_high ^ "x"; lone_low ^ "x" ]);
  Fest.test "large titles use UTF-8 bytes on the JavaScript runtime" (fun () ->
    let repeat n s = String.concat "" (List.init n (fun _ -> s)) in
    Fest.equal (Db_sync_checksum.oversized_title (repeat 1365 {js|界|js})) false Fest.expect;
    Fest.equal (Db_sync_checksum.oversized_title (repeat 1366 {js|界|js})) true Fest.expect;
    Fest.equal (Db_sync_checksum.oversized_title (repeat 1024 {js|🙂|js})) false Fest.expect;
    Fest.equal (Db_sync_checksum.oversized_title (repeat 1025 {js|🙂|js})) true Fest.expect);
  Fest.test "url parser accepts master host edge cases" (fun () ->
    Fest.equal (Ns_util.url_parses {js|https://例え.テスト/|js}) true Fest.expect;
    Fest.equal (Ns_util.url_parses "file://C:/docs/sample.pdf") true Fest.expect;
    Fest.equal (Ns_util.url_parses "http://127/") true Fest.expect);
  Fest.test "IPv6 URL literals match Node URL.canParse" (fun () ->
    List.iter
      (fun (input, expected) ->
         Fest.equal (url_can_parse input) expected Fest.expect;
         Fest.equal (Ns_util.url_parses input) expected Fest.expect)
      [ "http://[192.0.2.1::1]/", false
      ; "http://[192.0.2.1::]/", false
      ; "http://[::ffff:192.0.2.1]/", true ]);
  Fest.Promise.test "Markdown archive page filenames obey the ZIP UTF-8 byte budget" (fun () ->
    Worker_core.init ();
    let exact_title = repeat_text 84 {js|日|js} in
    let bmp_title = repeat_text 85 {js|日|js} in
    let percent_title = repeat_text 100 "%" in
    let astral_title = repeat_text 130 {js|😀|js} in
    let combining_title = repeat_text 120 (unicode_sample "e_nfd") in
    let titles =
      [ exact_title; bmp_title; percent_title; astral_title; combining_title ]
    in
    let conn =
      Datascript.conn_from_db
        (Datascript.empty_db ~schema:(Db_schema.schema ()) ())
    in
    let scalar a v = a, Datascript.One_value v in
    ignore
      (Datascript.transact_conn conn
         (List.mapi
            (fun index title ->
               let id = index + 1 in
               Datascript.Entity
                 { db_id = Some (Datascript.Entity_id id)
                 ; attrs =
                     [ scalar "block/uuid"
                         (Datascript.Uuid
                            (Printf.sprintf "00000000-0000-4000-8000-%012d" id))
                     ; scalar "block/name" (Datascript.String title)
                     ; scalar "block/title" (Datascript.String title) ]
                 })
            titles));
    let repo = "test/melange-markdown-archive-filenames" in
    Worker_state.set_datascript_conn repo conn;
    let carried_title content =
      if String.length content >= 8 && String.sub content 0 8 = "title:: " then
        match String.index_opt content '\n' with
        | Some newline when newline >= 8 ->
            Some (String.sub content 8 (newline - 8))
        | _ -> None
      else None
    in
    let check exported =
      let files =
        match exported with
        | Wire.Array items ->
            List.filter_map
              (function
                | Wire.Array [ Wire.String path; Wire.String content ] ->
                    Some (path, content)
                | _ -> None)
              items
        | _ -> []
      in
      Fest.expect |> Fest.equal (List.length files) (List.length titles);
      List.iter
        (fun (path, _) ->
           Fest.expect
           |> Fest.equal (buffer_utf8_length (archive_page_component path) <= 255)
                true)
        files;
      let find_carried title =
        List.find_opt
          (fun (_, content) -> carried_title content = Some title)
          files
      in
      List.iter
        (fun title ->
           match find_carried title with
           | Some (path, _) ->
               let units = Unicode.utf16_units path in
               let rec no_lone_surrogates i =
                 if i >= Array.length units then true
                 else
                   let u = units.(i) in
                   if u >= 0xD800 && u <= 0xDBFF then
                     i + 1 < Array.length units
                     && units.(i + 1) >= 0xDC00
                     && units.(i + 1) <= 0xDFFF
                     && no_lone_surrogates (i + 2)
                   else if u >= 0xDC00 && u <= 0xDFFF then false
                   else no_lone_surrogates (i + 1)
               in
               Fest.expect |> Fest.equal (no_lone_surrogates 0) true;
               Fest.expect
               |> Fest.equal (archive_digest_suffix path) (archive_digest title)
           | None ->
               Fest.expect |> Fest.equal true false)
        [ bmp_title; percent_title; astral_title; combining_title ];
      Fest.expect
      |> Fest.equal
           (List.exists
              (fun (path, content) ->
                path = {js|pages/|js} ^ exact_title ^ {js|.md|js}
                && content = "")
              files)
           true
    in
    promise_finally
      (promise_of_task
         (Db_worker_effect.map check
            (Dispatcher.invoke "thread-api/export-get-all-markdown-files"
               [ Wire.String repo; Wire.Map [] ])))
      (fun [@u] () -> Worker_state.drop_datascript_conn repo));
  Fest.test "Unicode snapshot and journal checksums match the CLJS server" (fun () ->
    let open Datascript in
    let schema = schema_of_edn_string "{:block/uuid {:db/unique :db.unique/identity}}" in
    let uuid = Uuid "0180a55d-0000-7000-0000-000000000001" in
    let e = Entity_id 83 in
    let db =
      empty_db ~schema ()
      |> db_with
           [ Add (e, "block/uuid", uuid)
           ; Add (e, "block/name", String (unicode_sample "sync_page"))
           ; Add (e, "block/title", String (unicode_sample "sync_title")) ]
    in
    let before = Db_sync_checksum.recompute_checksum db in
    Fest.equal before "33be0e894dfdda13" Fest.expect;
    let tx = with_tx db [ Add (e, "block/title", String {js|漢字🚀 hélène|js}) ] in
    let after = Db_sync_checksum.recompute_checksum tx.db_after in
    Fest.equal after "f6316f9583773d55" Fest.expect;
    Fest.equal
      (Db_sync_checksum.update_checksum before ~db_before:db
         ~db_after:tx.db_after ~tx_data:tx.tx_data)
      after Fest.expect);
  Fest.test "Unicode paths, file URLs, query splits and replacements" (fun () ->
    let check name ok = if not ok then failwith name in
    let key = "~E4~B8~AD~F0~9F~98~80" in
    check "Unicode matching preserves distinct page names"
      (Db_content.replace_page_ref {js|[[Notes]] [[Noteſ]] [[NOTES]]|js} "Notes" "id1"
       = {js|[[id1]] [[Noteſ]] [[id1]]|js});
    check "page names normalize accents and trim one slash per boundary"
      (Common_util.page_name_sanity (unicode_sample "page_path") = (unicode_sample "page_path_nfc")
       && Ldb.page_name_sanity_lc (unicode_sample "page_path") = (unicode_sample "page_path_lower")
       && Common_util.page_name_sanity "//Notes//" = "/Notes/");
    check "graph keys use UTF-8 and round trip"
      (Graph_dir.encode_graph_dir_name (unicode_sample "han_grin") = key
       && Graph_dir.decode_canonical_graph_dir_key key = Some (unicode_sample "han_grin")
       && Graph_dir.decode_canonical_graph_dir_key "~4E2D" = None);
    check "URL components encode bytes and decode exactly once"
      (Common_util.encode_uri_component (unicode_sample "han_grin") = "%E4%B8%AD%F0%9F%98%80"
       && Common_util.decode_uri_component {js|中%F0%9F%98%80%2520|js} = Some ((unicode_sample "han_grin") ^ "%20")
       && Common_util.decode_uri_component "%ED%A0%80" = None
       && Common_util.decode_uri_component "%2" = None);
    check "joining a URL preserves escaped separators and encoded names"
      (Common_path.url_join "file:///a%23b/%2F/%2520" [((unicode_sample "han_grin") ^ ".pdf")]
       = "file:///a%23b/%2F/%2520/%E4%B8%AD%F0%9F%98%80.pdf");
    check "file graph import decodes complete scalars and keeps malformed escapes"
      (Gp_extract.tri_lb_title_parsing "%E4%B8%AD%FF%F0%9F%98%80" = {js|中%FF😀|js});
    let replace pattern input =
      Regexp.replace_all (Regexp.compile pattern) input
        ~f:(fun ~match_:_ ~groups:_ ~offset:_ ~input:_ -> "|") in
    check "Unicode regexp dot, class, range, escaped pair, NBSP and empty matches"
      (replace "^." {js|中A|js} = "|A"
       && replace {js|[中]|js} (unicode_sample "han_grin") = {js||😀|js}
       && replace {js|[一-龥]+|js} {js|中山😀|js} = {js||😀|js}
       && replace "." (unicode_sample "han_grin") = "||"
       && replace "\\ud83d\\ude00" {js|😀x|js} = "|x"
       && replace "\\s" {js|a b|js} = "a|b"
       && replace "(?:)" ((unicode_sample "han_grin") ^ "x") = {js||中|😀|x||js});
    check "PDF annotation names preserve Unicode and remove control characters"
      (Gp_exporter.pdf_annotation_md_name {js|assets/中文😀.pdf|js} = {js|hls__中文😀.md|js});
    check "split preserves the text after a matched scalar"
      (Edn_eval.apply_edn ~entity_attr:(fun _ _ -> Datascript.Nil)
         {js|(fn [_] (clojure.string/split "中A" #"^."))|js} []
       = Wire.Array [ Wire.String ""; Wire.String "A" ]
       && Edn_eval.apply_edn ~entity_attr:(fun _ _ -> Datascript.Nil)
            {js|(fn [_] (clojure.string/split "😀A" #"(?=A)"))|js} []
          = Wire.Array [ Wire.String {js|😀|js}; Wire.String "A" ]);
    ());
  Fest.test "SCI partitions entity tuples using the current query snapshot" (fun () ->
    let row id = Wire.Array [Wire.Tagged ("datascript/Entity", Wire.Int id); Wire.Int id] in
    let transform =
      {|(fn [rows] (->> rows (partition-by (fn [[e _]] (e :block/title))) (map first)))|}
    in
    let apply second =
      let entity_attr id = function
        | "block/title" -> Datascript.String (if id = 2 then second else {js|中文😀|js})
        | _ -> Datascript.Nil
      in
      Edn_eval.apply_edn ~entity_attr transform [row 1; row 2; row 3]
    in
    Fest.deep_equal (apply {js|中文😀|js}) (Wire.Array [row 1]) Fest.expect;
    Fest.deep_equal (apply "changed") (Wire.Array [row 1; row 2; row 3]) Fest.expect);
  Fest.test "SCI orders entity tuples by database id" (fun () ->
    let row id = Wire.Array [Wire.Tagged ("datascript/Entity", Wire.Int id)] in
    let result = Edn_eval.apply_edn ~entity_attr:(fun _ _ -> Datascript.Nil)
        "(fn [rows] (sort-by first rows))" [row 12; row 2] in
    Fest.deep_equal result (Wire.Array [row 2; row 12]) Fest.expect;
    let rejected source =
      try
        ignore (Edn_eval.apply_edn ~entity_attr:(fun _ _ -> Datascript.Nil) source [row 1]);
        false
      with Failure _ -> true
    in
    Fest.equal (rejected "(fn [[[e]]] (compare e 1))") true Fest.expect;
    Fest.equal (rejected "(fn [[[e]]] (compare 1 e))") true Fest.expect);
  Fest.test "SCI lazy rows use query arrays and explicit lists retain their tag" (fun () ->
    let result = Edn_eval.apply_edn ~entity_attr:(fun _ _ -> Datascript.Nil)
        {|(fn [rows] (concat (map #(map string/upper-case %) rows) [(list "literal")]))|}
        [Wire.Array [Wire.String "notes"]] in
    Fest.deep_equal result
      (Wire.Array [Wire.Array [Wire.String "NOTES"]; Wire.List [Wire.String "literal"]]) Fest.expect);
  Fest.test "SCI compares entity idents in either operand position" (fun () ->
    let entity_attr _ = function
      | "db/ident" -> Datascript.Keyword "logseq.class/Page"
      | _ -> Datascript.Nil
    in
    let result = Edn_eval.apply_edn ~entity_attr
        "(fn [[e]] [(= e :logseq.class/Page) (= :logseq.class/Page e) (not= e 1)])"
        [Wire.Tagged ("datascript/Entity", Wire.Int 1)] in
    Fest.deep_equal result (Wire.Array [Wire.Bool true; Wire.Bool true; Wire.Bool true]) Fest.expect);
  Fest.test "SCI limits lazy functions and isolates query definitions" (fun () ->
    let run source = Edn_eval.eval_function_macro [] source in
    let fails source = try ignore (run source); false with Failure _ -> true in
    Fest.equal (fails "(count (repeat 100001 1))") true Fest.expect;
    Fest.equal (fails "(do (def query-local 1) (throw (ex-info \"stop\" {})))") true Fest.expect;
    Fest.equal (fails "query-local") true Fest.expect;
    Fest.deep_equal (run "(range 3)") (Wire.Array [Wire.Int 0; Wire.Int 1; Wire.Int 2]) Fest.expect);
  Fest.test "SCI empty separators preserve astral characters" (fun () ->
    let result = Edn_eval.apply_edn ~entity_attr:(fun _ _ -> Datascript.Nil)
        {js|(fn [_] [(string/split "😀ab" #"" 3) (string/split "😀" "")])|js} [] in
    Fest.deep_equal result
      (Wire.Array [Wire.Array [Wire.String ""; Wire.String {js|😀|js}; Wire.String "ab"];
                   Wire.Array [Wire.String {js|😀|js}]]) Fest.expect);
  Fest.test "Node graph keys preserve literal escapes and lookalike names" (fun () ->
      let path repo = Asset_store.path ~repo ~name:"file" in
      List.iter (fun (a, b) ->
          Fest.equal (Graph_dir.same_repo a b) false Fest.expect;
          Fest.equal (path a <> path b) true Fest.expect)
        [ "logseq_db_A B", "logseq_db_A%20B"
        ; {js|logseq_db_é|js}, {js|logseq_db_Ã©|js}
        ; {js|logseq_db_图😀|js}, {js|logseq_db_图😁|js} ]);
  Fest.test "OPFS directory limits count the leading dot and UTF-8 bytes" (fun () ->
    let repeat n text = String.concat "" (List.init n (fun _ -> text)) in
    List.iter (fun name ->
      let repo = "logseq_db_" ^ name in
      let bytes = buffer_utf8_length ("." ^ Graph_dir.pool_name repo) in
      Fest.equal (Endpoint_lifecycle.pool_dir_too_long repo) (bytes > 255) Fest.expect)
      [String.make 242 'a'; String.make 243 'a'; repeat 80 {js|中|js} ^ "ab";
       repeat 81 {js|中|js}; repeat 60 {js|😀|js} ^ "ab"; repeat 61 {js|😀|js}]);
  Fest.test "browser runtime reads worker URL flags" (fun () ->
    let previous_process = browser_process in
    let previous_location = browser_location in
    let restore () =
      set_browser_process browser_global previous_process;
      set_browser_location browser_global previous_location
    in
    let run () =
      set_browser_process browser_global Js.Undefined.empty;
      List.iter (fun (query, owner, publishing) ->
        set_browser_location browser_global
          (Js.Undefined.return [%mel.obj { search = query; href = "http://localhost/worker.js" ^ query }]);
        Fest.equal (Runtime_env.owner_source ()) owner Fest.expect;
        Fest.equal (Runtime_env.publishing ()) publishing Fest.expect)
        [ "?electron=true", "electron", false
        ; "?electron=false&publishing=false", "browser", false ]
    in
    match run () with
    | () -> restore ()
    | exception error -> restore (); raise error);
  Fest.test "owner UI requests and error reports do not reach other tabs" (fun () ->
    let previous_process = browser_process in
    let previous_self = browser_self in
    let owner_messages = ref [] in
    let relayed = ref [] in
    let restore () =
      set_browser_process browser_global previous_process;
      set_browser_self browser_global previous_self;
      Broadcast.set_extra_poster None
    in
    let run () =
        set_browser_process browser_global Js.Undefined.empty;
        set_browser_self browser_global
          (Js.Undefined.return
             [%mel.obj { postMessage = (fun payload -> owner_messages := payload :: !owner_messages) }]);
        Broadcast.set_extra_poster
          (Some (fun ~kind ~transit_payload:_ -> relayed := kind :: !relayed));
        !Sync_platform.post_message_fn "request";
        Db_listener.capture_error "test" Wire.Nil Wire.Nil
    in
    (match run () with
     | () -> restore ()
     | exception error -> restore (); raise error);
    Fest.equal (List.length !owner_messages) 2 Fest.expect;
    Fest.equal !relayed [] Fest.expect);
  Fest.Promise.test "binary asset files preserve every byte on disk" (fun () ->
    let payload = String.init 33071 (fun i -> Char.chr (i mod 256)) in
    let directory = mkdtemp (Filename.concat (tmpdir ()) "asset-binary-") in
    let source = Filename.concat directory "source.png" in
    let destination = Filename.concat directory "destination.png" in
    Node.Fs.writeFileSync source payload `latin1;
    promise_of_task
      (Db_worker_effect.bind (File_sys.read_binary source) (fun actual ->
         Fest.equal actual payload Fest.expect;
         Db_worker_effect.map
           (fun () ->
             Fest.equal (Node.Fs.readFileSync destination `latin1) payload Fest.expect;
             Node.Fs.unlinkSync source;
             Node.Fs.unlinkSync destination;
             Node.Fs.rmdirSync directory)
           (File_sys.write_binary destination payload))));
  Fest.Promise.test "browser asset ArrayBuffer survives encryption" (fun () ->
    let payload = String.init 33071 (fun i -> Char.chr (i mod 256)) in
    let previous_process = browser_process in
    let previous_pfs = browser_pfs in
    let restore () =
      set_browser_process browser_global previous_process;
      set_browser_pfs browser_global previous_pfs
    in
    set_browser_process browser_global Js.Undefined.empty;
    set_browser_pfs browser_global
      (Js.Undefined.return
         [%mel.obj
           { readFile = (fun _path -> Js.Promise.resolve (U8a.buffer (U8a.of_string payload))) }]);
    let task = Asset_store.read_bytes ~repo:"logseq_db_binary" ~name:"image.png" in
    restore ();
    promise_of_task
      (Db_worker_effect.bind task (fun actual ->
           Fest.equal (String.length actual) (String.length payload) Fest.expect;
           Fest.equal actual payload Fest.expect;
           Db_worker_effect.bind (Crypto.Aes_gcm.generate ()) (fun key ->
             Db_worker_effect.bind
               (Sync_crypt.encrypt_uint8array_impl (Wire.Binary key) actual)
               (fun encrypted ->
                 Db_worker_effect.map
                   (fun decoded -> Fest.equal decoded payload Fest.expect)
                   (Sync_crypt.decrypt_uint8array_impl (Wire.Binary key) encrypted))))))

external file_lstat : string -> Js.Json.t Js.Promise.t = "lstat" [@@mel.module "fs/promises"]

let () =
  Fest.Promise.test "Node asset publication preserves a competing file" (fun () ->
    let open Db_worker_effect.Infix in
    let repo = "logseq_db_" ^ Uuid_gen.uuid () and name = "image.png" in
    let path = Asset_store.path ~repo ~name in
    let payload = String.init 256 Char.chr in
    let run =
      Asset_store.write_bytes_if_absent ~repo ~name payload >>= fun created ->
      Asset_store.write_bytes_if_absent ~repo ~name "different" >>= fun replaced ->
      Asset_store.read_bytes ~repo ~name >>= fun actual ->
      Fest.equal created true Fest.expect;
      Fest.equal replaced false Fest.expect;
      Fest.equal actual payload Fest.expect;
      Db_worker_effect.pure ()
    in
    promise_finally (promise_of_task run)
      (fun [@u] () -> cleanup_dir (Filename.dirname (Filename.dirname path))))

let () =
  Fest.Promise.test "browser asset publication tolerates a concurrent mkdir" (fun () ->
    let previous_process = browser_process and previous_pfs = browser_pfs in
    let missing = Filename.concat (tmpdir ()) (Uuid_gen.uuid ()) in
    let created = ref false in
    let writes = ref 0 in
    set_browser_process browser_global Js.Undefined.empty;
    set_browser_pfs browser_global (Js.Undefined.return [%mel.obj
      { stat = (fun path ->
          if not !created && Filename.basename path = "assets" then
            Js.Promise.reject (Failure "missing directory")
          else Js.Promise.resolve (Js.Dict.fromList ["type", "dir"]));
        mkdir = (fun _path ->
          created := true;
          Js.Promise.reject (Failure "directory already created"));
        lstat = (fun path ->
          if Filename.basename path = "unreadable" then Js.Promise.reject (Failure "denied")
          else file_lstat missing);
        writeFile = (fun _path _payload -> incr writes; Js.Promise.resolve ());
        flush = (fun () -> Js.Promise.resolve ()) }]);
    let open Db_worker_effect.Infix in
    let publish name = Asset_store.write_bytes_if_absent ~repo:"logseq_db_first" ~name "data" in
    let run =
      publish "file" >>= fun written ->
      Fest.equal written true Fest.expect;
      outcome_of_task (Db_worker_effect.map ignore (publish "unreadable")) >>= fun error ->
      Fest.equal (Option.is_some error) true Fest.expect;
      Fest.equal !writes 1 Fest.expect;
      Db_worker_effect.pure ()
    in
    promise_finally (promise_of_task run) (fun [@u] () ->
        set_browser_process browser_global previous_process;
        set_browser_pfs browser_global previous_pfs))

let () =
  Fest.Promise.test "browser asset writes flush metadata before completion" (fun () ->
    let previous_process = browser_process and previous_pfs = browser_pfs in
    let after_write, signal_after_write = Db_worker_effect.wait () in
    let flush_gate, finish_flush = Db_worker_effect.wait () in
    let events = ref [] in
    set_browser_process browser_global Js.Undefined.empty;
    set_browser_pfs browser_global (Js.Undefined.return [%mel.obj
      { stat = (fun _path -> Js.Promise.resolve (Js.Dict.fromList ["type", "dir"]));
        writeFile = (fun _path _payload ->
          events := "write" :: !events;
          let byte_write = Js.Promise.resolve () in
          (* The first turn is attached before the production write handler,
             so its continuation is queued behind that handler. The second
             turn therefore observes the state after the production write
             continuation without using timers or arbitrary delays. *)
          let first_turn =
            Js.Promise.then_ (fun () -> Js.Promise.resolve ()) byte_write
          in
          ignore
            (Js.Promise.then_ (fun () ->
               Db_worker_effect.wakeup signal_after_write ();
               Js.Promise.resolve ()) first_turn);
          byte_write);
        flush = (fun () ->
          events := "flush" :: !events;
          promise_of_task flush_gate) }]);
    let write = Asset_store.write_bytes ~repo:"logseq_db_durable" ~name:"image.png" "bytes" in
    let write_promise = promise_of_task write in
    let write_completion =
      Js.Promise.then_ (fun () ->
        if Db_worker_effect.is_pending flush_gate then
          failwith "asset write completed before its metadata flush";
        Js.Promise.resolve ()) write_promise
    in
    let run =
      Js.Promise.then_ (fun () ->
        Fest.equal (Db_worker_effect.is_pending write) true Fest.expect;
        Db_worker_effect.wakeup finish_flush ();
        Js.Promise.then_ (fun () ->
          Fest.equal (String.concat "," (List.rev !events)) "write,flush" Fest.expect;
          Js.Promise.resolve ()) write_completion)
        (promise_of_task after_write)
    in
    promise_finally run (fun [@u] () ->
        set_browser_process browser_global previous_process;
        set_browser_pfs browser_global previous_pfs))

let () =
  Fest.Promise.test "browser asset I/O never adopts a deleted graph's encoded files" (fun () ->
    let previous_process = browser_process and previous_pfs = browser_pfs in
    let files = Hashtbl.create 3 in
    Hashtbl.add files "/A%20B/assets/file" "orphan";
    Hashtbl.add files "/Field%2fNotes/assets/file" "existing";
    set_browser_process browser_global Js.Undefined.empty;
    set_browser_pfs browser_global (Js.Undefined.return [%mel.obj {
      stat = (fun _ -> Js.Promise.resolve (Js.Dict.fromList ["type", "dir"]));
      readFile = (fun path ->
          Js.Promise.resolve (U8a.buffer (U8a.of_string (Hashtbl.find files path))));
      writeFile = (fun path data ->
          Hashtbl.replace files path (U8a.to_string data);
          Js.Promise.resolve ());
      flush = (fun () -> Js.Promise.resolve ());
      unlink = (fun path -> Hashtbl.remove files path; Js.Promise.resolve ()) }]);
    let open Db_worker_effect.Infix in
    let run =
      let a = "logseq_db_A B" and b = "logseq_db_A%20B" in
      Asset_store.read_bytes ~repo:"logseq_db_Field%2fNotes" ~name:"file" >>= fun existing ->
      Fest.equal existing "existing" Fest.expect;
      Asset_store.write_bytes ~repo:a ~name:"file" "first" >>= fun () ->
      Asset_store.write_bytes ~repo:b ~name:"file" "second" >>= fun () ->
      Asset_store.read_bytes ~repo:a ~name:"file" >>= fun first ->
      Asset_store.delete ~repo:a ~name:"file" >>= fun () ->
      Asset_store.read_bytes ~repo:b ~name:"file" >>= fun second ->
      Fest.equal first "first" Fest.expect;
      Fest.equal second "second" Fest.expect;
      Fest.equal (Hashtbl.find files "/A%20B/assets/file") "orphan" Fest.expect;
      Db_worker_effect.pure ()
    in
    promise_finally (promise_of_task run) (fun [@u] () ->
        set_browser_process browser_global previous_process;
        set_browser_pfs browser_global previous_pfs));
  Fest.Promise.test "browser graph cleanup removes only its owned asset tree" (fun () ->
    let previous_process = browser_process and previous_pfs = browser_pfs in
    let removed = ref [] in
    let root = "/Delete fixture/assets" in
    let remove path = removed := path :: !removed; Js.Promise.resolve () in
    set_browser_process browser_global Js.Undefined.empty;
    set_browser_pfs browser_global (Js.Undefined.return [%mel.obj {
      lstat = (fun path -> Js.Promise.resolve
          (Js.Dict.fromList ["type", if Filename.basename path = "x.png" then "file" else "dir"]));
      readdir = (fun path ->
        if path = "/A%20B/assets-v2" then Js.Promise.resolve [||]
        else if path = root then Js.Promise.resolve [|"nested"|]
        else if path = root ^ "/nested" then Js.Promise.resolve [|"x.png"|]
        else failwith "Unexpected graph cleanup path");
      unlink = remove;
      rmdir = remove }]);
    let open Db_worker_effect.Infix in
    let run =
      Asset_store.remove_graph_files ~repo:"logseq_db_." >>= fun () ->
      Asset_store.remove_graph_files ~repo:"logseq_db_.." >>= fun () ->
      Asset_store.remove_graph_files ~repo:"logseq_db_other/.." >>= fun () ->
      Fest.equal (Asset_store.path ~repo:"logseq_db_A B" ~name:"x.png")
        "/A B/assets/x.png" Fest.expect;
      Fest.equal (Asset_store.path ~repo:"logseq_db_A%20B" ~name:"x.png")
        "/A%20B/assets-v2/x.png" Fest.expect;
      Fest.equal (Asset_store.path ~repo:("logseq_db_" ^ (unicode_sample "han_grin")) ~name:"x.png")
        ("/" ^ (unicode_sample "han_grin") ^ "/assets/x.png") Fest.expect;
      Asset_store.remove_graph_files ~repo:"logseq_db_A%20B" >>= fun () ->
      Asset_store.remove_graph_files ~repo:"logseq_db_Delete fixture" >>= fun () ->
      Fest.equal (!removed = [root; root ^ "/nested"; root ^ "/nested/x.png"; "/A%20B/assets-v2"]) true Fest.expect;
      Db_worker_effect.pure ()
    in
    promise_finally (promise_of_task run) (fun [@u] () ->
        set_browser_process browser_global previous_process;
        set_browser_pfs browser_global previous_pfs))

let () =
  Fest.Promise.test "graph replacement waits for a browser asset write already in progress" (fun () ->
    Worker_core.init ();
    let repo = "logseq_db_asset-handoff" in
    let before = "0180a55d-0000-7000-0000-000000000010" in
    let after = "0180a55d-0000-7000-0000-000000000011" in
    let graph id =
      let conn = Datascript.create_conn ~schema:(Db_schema.schema ()) () in
      Sync_download.set_graph_sync_metadata conn id false;
      conn in
    let source = graph before and replacement = graph after in
    let snapshot = Transit_codec.to_string
        (Ds_wire.transit_of_serializable_db (Datascript.serializable (Datascript.Conn.db replacement))) in
    let previous_process = browser_process and previous_pfs = browser_pfs in
    let previous_self = browser_self in
    let restore () =
      set_browser_process browser_global previous_process;
      set_browser_pfs browser_global previous_pfs;
      set_browser_self browser_global previous_self;
      Worker_state.drop_datascript_conn repo
    in
    let started, signal_started = Db_worker_effect.wait () in
    let completion, finish = Db_worker_effect.wait () in
    let written = ref None in
    let missing = Filename.concat (tmpdir ()) (Uuid_gen.uuid ()) in
    set_browser_process browser_global Js.Undefined.empty;
    set_browser_self browser_global (Js.Undefined.return
      [%mel.obj { postMessage = (fun _payload -> ()) }]);
    set_browser_pfs browser_global (Js.Undefined.return [%mel.obj
      { stat = (fun _path -> Js.Promise.resolve (Js.Dict.fromList ["type", "dir"]));
        lstat = (fun _path -> match !written with
          | None -> file_lstat missing
          | Some _ -> Js.Promise.resolve Js.Json.null);
        writeFile = (fun _path payload ->
          Db_worker_effect.wakeup signal_started ();
          promise_of_task (Db_worker_effect.map (fun () ->
              written := Some (U8a.to_string payload)) completion));
        flush = (fun () -> Js.Promise.resolve ()) }]);
    Worker_state.set_datascript_conn repo source;
    let write = Sync_assets.write_asset_bytes repo "image" "png" "pending bytes" in
    let run = Db_worker_effect.bind started (fun () ->
        let competing = Asset_store.write_bytes_if_absent ~repo ~name:"image.png" "other bytes" in
        let reset = Dispatcher.invoke "thread-api/reset-db" [ Wire.String repo; Wire.String snapshot ] in
        let waited = Db_worker_effect.is_pending reset in
        let original_was_open = Sync_util.get_graph_id repo = Some before in
        Db_worker_effect.wakeup finish ();
        Db_worker_effect.bind (Db_worker_effect.both write competing) (fun results ->
          Db_worker_effect.map (fun _ ->
            Fest.equal (fst results) true Fest.expect;
            Fest.equal (snd results) false Fest.expect;
            Fest.equal !written (Some "pending bytes") Fest.expect;
            Fest.equal waited true Fest.expect;
            Fest.equal original_was_open true Fest.expect;
            Fest.equal (Sync_util.get_graph_id repo = Some after) true Fest.expect) reset)) in
    promise_finally (promise_of_task run) (fun [@u] () -> restore ()))

let contains haystack needle =
  match Js.String.indexOf ~search:needle haystack with
  | -1 -> false
  | _ -> true

let repo = "test/melange-graph"

let schema_args () =
  Transit_codec.to_string
    (Wire.Array
       [
         Wire.String repo;
         Wire.Map
           [
             ( Wire.Keyword "schema",
               Wire.Map
                 [
                   ( Wire.Keyword "block/name",
                     Wire.Map [ (Wire.Keyword "db/unique", Wire.Keyword "db.unique/identity") ] );
                 ] );
           ];
       ])

let with_sqlite_transaction_db f =
  let db = Sqlite.open_db ~path:":memory:" in
  Sqlite.exec db ~sql:"PRAGMA foreign_keys=ON" ~bind:[||];
  Sqlite.exec db ~sql:"CREATE TABLE parent(id INTEGER PRIMARY KEY)" ~bind:[||];
  Sqlite.exec db
    ~sql:"CREATE TABLE child(pid INTEGER REFERENCES parent(id) DEFERRABLE INITIALLY DEFERRED)"
    ~bind:[||];
  match f db with
  | result -> Sqlite.close db; result
  | exception exn -> Sqlite.close db; raise exn

let sqlite_exec db sql = Sqlite.exec db ~sql ~bind:[||]

let sqlite_check_rows db table expected =
  let actual = Sqlite.query db ~sql:("SELECT * FROM " ^ table) ~bind:[||] in
  if actual <> expected then failwith ("unexpected rows in " ^ table)

let sqlite_expect_error f =
  match f () with
  | _ -> failwith "expected SQLite transaction failure"
  | exception Sqlite.Sqlite_error _ -> ()

let sqlite_expect_callback_error expected f =
  match f () with
  | _ -> failwith "expected callback failure"
  | exception exn -> if exn <> expected then raise exn

let sqlite_check_reusable db =
  (* A new BEGIN proves SQLite left the failed transaction; a nested call
     also proves the wrapper selects SAVEPOINT again at the right depth. *)
  let result = Sqlite.transaction db (fun () ->
      Sqlite.transaction db (fun () -> sqlite_exec db "INSERT INTO parent VALUES (99)");
      "committed") in
  if result <> "committed" then failwith "lost transaction result";
  sqlite_check_rows db "parent" [[| Sqlite.Integer 99L |]]

let sqlite_transaction_cases =
  [ "sqlite nested transaction commits and returns result", (fun () ->
        with_sqlite_transaction_db (fun db ->
            sqlite_check_reusable db));
    "sqlite callback failure rolls back outer transaction", (fun () ->
        with_sqlite_transaction_db (fun db ->
            let original = Failure "outer callback" in
            sqlite_expect_callback_error original (fun () ->
                Sqlite.transaction db (fun () ->
                    sqlite_exec db "INSERT INTO parent VALUES (1)";
                    raise original));
            sqlite_check_rows db "parent" [];
            sqlite_check_reusable db));
    "sqlite nested callback failure preserves parent transaction", (fun () ->
        with_sqlite_transaction_db (fun db ->
            Sqlite.transaction db (fun () ->
                sqlite_exec db "INSERT INTO parent VALUES (1)";
                let original = Failure "nested callback" in
                sqlite_expect_callback_error original (fun () ->
                    Sqlite.transaction db (fun () ->
                        sqlite_exec db "INSERT INTO parent VALUES (2)";
                        raise original));
                sqlite_check_rows db "parent" [[| Sqlite.Integer 1L |]];
                Sqlite.transaction db (fun () ->
                    sqlite_exec db "INSERT INTO parent VALUES (3)"));
            sqlite_check_rows db "parent"
              [[| Sqlite.Integer 1L |]; [| Sqlite.Integer 3L |]]));
    "sqlite commit failure rolls back deferred foreign key", (fun () ->
        with_sqlite_transaction_db (fun db ->
            sqlite_expect_error (fun () ->
                Sqlite.transaction db (fun () ->
                    sqlite_exec db "INSERT INTO child VALUES (1)"));
            sqlite_check_rows db "child" [];
            sqlite_check_reusable db));
    "sqlite outer commit failure rolls back released nested savepoint", (fun () ->
        with_sqlite_transaction_db (fun db ->
            sqlite_expect_error (fun () ->
                Sqlite.transaction db (fun () ->
                    sqlite_exec db "INSERT INTO parent VALUES (2)";
                    Sqlite.transaction db (fun () ->
                        sqlite_exec db "INSERT INTO child VALUES (1)")));
            sqlite_check_rows db "parent" [];
            sqlite_check_rows db "child" [];
            sqlite_check_reusable db));
    "sqlite release failure rolls back before propagating", (fun () ->
        with_sqlite_transaction_db (fun db ->
            let original = Failure "abort outer after release failure" in
            sqlite_expect_callback_error original (fun () ->
                Sqlite.transaction db (fun () ->
                    sqlite_expect_error (fun () ->
                        Sqlite.transaction db (fun () ->
                            (* Turn the wrapper's first nested savepoint into
                               a transaction savepoint: SQLite checks deferred
                               foreign keys on RELEASE of this outermost one.
                               This deterministically fails the real RELEASE,
                               without mocking the database or exec. *)
                            sqlite_exec db "ROLLBACK";
                            sqlite_exec db "SAVEPOINT __logseq_tx_1";
                            sqlite_exec db "INSERT INTO child VALUES (1)"));
                    sqlite_check_rows db "child" [];
                    raise original));
            sqlite_check_reusable db));
    "sqlite rollback failure preserves original callback error", (fun () ->
        with_sqlite_transaction_db (fun db ->
            let original = Failure "callback already rolled back" in
            sqlite_expect_callback_error original (fun () ->
                Sqlite.transaction db (fun () ->
                    sqlite_exec db "INSERT INTO parent VALUES (1)";
                    sqlite_exec db "ROLLBACK";
                    raise original));
            sqlite_check_rows db "parent" [];
            sqlite_check_reusable db));
    "sqlite begin failure leaves wrapper reusable", (fun () ->
        with_sqlite_transaction_db (fun db ->
            sqlite_exec db "BEGIN";
            sqlite_expect_error (fun () -> Sqlite.transaction db (fun () -> ()));
            sqlite_exec db "ROLLBACK";
            sqlite_check_reusable db)) ]

let () =
  List.iter (fun (name, f) -> Fest.test name f) sqlite_transaction_cases;

  Fest.Promise.test "node kv write waits for the shared sqlite lock" (fun () ->
      let directory = mkdtemp (Filename.concat (tmpdir ()) "kv-lock-") in
      let cleanup () =
        if Node.Fs.existsSync directory then begin
          Array.iter
            (fun entry -> Node.Fs.unlinkSync (Filename.concat directory entry))
            (Node.Fs.readdirSync directory);
          Node.Fs.rmdirSync directory
        end
      in
      set_env "LOGSEQ_WORKER_KV_DIR" directory;
      let lock_db =
        Sqlite.open_db ~path:(Filename.concat directory ".kv-store-write.sqlite")
      in
      Sqlite.exec lock_db ~sql:"begin immediate" ~bind:[||];
      let write = Idb.set "first" "a" in
      let pending_while_locked = Db_worker_effect.is_pending write in
      (try Sqlite.exec lock_db ~sql:"rollback" ~bind:[||] with _ -> ());
      Sqlite.close lock_db;
      promise_finally
        (promise_of_task
           (Db_worker_effect.bind write (fun () ->
                Db_worker_effect.map
                  (fun value ->
                    Fest.expect |> Fest.equal pending_while_locked true;
                    Fest.expect |> Fest.equal value (Some "a"))
                  (Idb.get "first"))))
        (fun [@u] () ->
          set_env "LOGSEQ_WORKER_KV_DIR" "";
          cleanup ()));

  (* cljs platform_node_kv_store_test.cljs:
     (deftest failed-rename-cleans-up-the-temporary-kv-file ...) *)
  Fest.Promise.test "failed-rename-cleans-up-the-temporary-kv-file" (fun () ->
      let directory = mkdtemp (Filename.concat (tmpdir ()) "kv-rename-failure-") in
      let kv_path = Filename.concat directory "kv-store.json" in
      let original_rename = Fs_hook.rename_sync Fs_hook.fs in
      let injection_message = "Injected rename failure" in
      let restore () =
        Fs_hook.set_rename_sync Fs_hook.fs original_rename;
        set_env "LOGSEQ_WORKER_KV_DIR" "";
        cleanup_dir directory
      in
      set_env "LOGSEQ_WORKER_KV_DIR" directory;
      let run =
        Db_worker_effect.bind (Idb.set "key" "before") (fun () ->
            Fs_hook.set_rename_sync Fs_hook.fs
              (fun [@u] from to_path ->
                 if to_path = kv_path then Js.Exn.raiseError injection_message;
                 original_rename from to_path [@u]);
            Db_worker_effect.bind (outcome_of_task (Idb.set "key" "failed"))
              (fun rejected ->
                Fs_hook.set_rename_sync Fs_hook.fs original_rename;
                Db_worker_effect.bind (Idb.get "key") (fun previous ->
                    let leftovers =
                      Array.to_list (Node.Fs.readdirSync directory)
                      |> List.filter (fun name ->
                             String.length name >= 19
                             && String.sub name 0 19 = ".kv-store.json.tmp-")
                    in
                    Fest.expect
                    |> Fest.equal
                         (match rejected with
                          | Some (Js.Exn.Error err) ->
                              Js.Exn.message err = Some injection_message
                          | _ -> false)
                         true;
                    Fest.expect |> Fest.equal previous (Some "before");
                    Fest.expect |> Fest.equal (leftovers = []) true;
                    Db_worker_effect.bind (Idb.set "key" "retry") (fun () ->
                        Db_worker_effect.map
                          (fun value -> Fest.expect |> Fest.equal value (Some "retry"))
                          (Idb.get "key")))))
      in
      promise_finally (promise_of_task run) (fun [@u] () -> restore ()));

  (* cljs platform_node_kv_store_test.cljs:
     (deftest kv-store-keeps-existing-keys-when-a-write-cannot-read-them ...)
     File_sys.wrap intentionally converts the js read exception into a
     Failure carrying its message, so this port checks rejection and state
     preservation rather than object identity. *)
  Fest.Promise.test
    "kv-store-keeps-existing-keys-when-a-write-cannot-read-them"
    (fun () ->
      let directory = mkdtemp (Filename.concat (tmpdir ()) "kv-read-failure-") in
      let kv_path = Filename.concat directory "kv-store.json" in
      let original_read = Fs_hook.read_file_sync Fs_hook.fs in
      let restore () =
        Fs_hook.set_read_file_sync Fs_hook.fs original_read;
        set_env "LOGSEQ_WORKER_KV_DIR" "";
        cleanup_dir directory
      in
      set_env "LOGSEQ_WORKER_KV_DIR" directory;
      let run =
        Db_worker_effect.bind (Idb.set "existing" "kept") (fun () ->
            Fs_hook.set_read_file_sync Fs_hook.fs
              (fun [@u] path encoding ->
                 if path = kv_path then Js.Exn.raiseError "Injected read I/O failure";
                 original_read path encoding [@u]);
            Db_worker_effect.bind (outcome_of_task (Idb.set "next" "pending"))
              (fun rejected ->
                Fs_hook.set_read_file_sync Fs_hook.fs original_read;
                Db_worker_effect.bind (Idb.get "existing") (fun existing ->
                    Db_worker_effect.bind (Idb.get "next") (fun next ->
                        Fest.expect
                        |> Fest.equal
                             (match rejected with
                              | Some (Failure message) ->
                                  message = "Injected read I/O failure"
                              | _ -> false)
                             true;
                        Fest.expect |> Fest.equal existing (Some "kept");
                        Fest.expect |> Fest.equal next None;
                        Db_worker_effect.bind (Idb.set "next" "retry") (fun () ->
                            Db_worker_effect.bind (Idb.get "existing")
                              (fun existing_after_retry ->
                                Db_worker_effect.map
                                  (fun next_after_retry ->
                                    Fest.expect |> Fest.equal existing_after_retry (Some "kept");
                                    Fest.expect |> Fest.equal next_after_retry (Some "retry"))
                                  (Idb.get "next")))))))
      in
      promise_finally (promise_of_task run) (fun [@u] () -> restore ()));

  (* cljs platform_node_kv_store_test.cljs:
     (deftest kv-store-keeps-both-writes-when-a-writer-pauses-before-rename ...)
     Not portable as written: the node implementation uses synchronous
     fs.renameSync inside write_private_atomic. Rebinding that method cannot
     yield the effect while preserving the synchronous call contract, and
     blocking inside it would freeze the event loop before a peer writer
     could start. There is no narrow seam for pausing after temp-file write
     and before rename; the lock-contended overlap oracle is covered by the
     next test together with "node kv write waits for the shared sqlite
     lock". *)

  (* cljs platform_node_kv_store_test.cljs:
     (deftest kv-store-keeps-every-key-of-overlapping-writers-test ...)
     Node file IO in this runtime is synchronous, so writes cannot overlap
     between read and rename. Holding the sqlite write lock makes every
     writer overlap while waiting for the critical section; releasing it
     exercises the same shared-lock ordering oracle. *)
  Fest.Promise.test "kv-store-keeps-every-key-of-overlapping-writers-test" (fun () ->
      let directory = mkdtemp (Filename.concat (tmpdir ()) "kv-overlap-") in
      let restore () =
        set_env "LOGSEQ_WORKER_KV_DIR" "";
        cleanup_dir directory
      in
      set_env "LOGSEQ_WORKER_KV_DIR" directory;
      let lock_path = Filename.concat directory ".kv-store-write.sqlite" in
      let lock_db = Sqlite.open_db ~path:lock_path in
      Sqlite.exec lock_db ~sql:"begin immediate" ~bind:[||];
      let writer_keys writer =
        List.init 5 (fun key -> Printf.sprintf "writer-%d-key-%d" writer key)
      in
      let all_keys = List.concat_map writer_keys [ 0; 1; 2; 3 ] in
      let writes =
        Db_worker_effect.all
          (List.map (fun key -> Idb.set key key) all_keys)
      in
      let all_pending_before_release =
        Db_worker_effect.is_pending writes
      in
      (try Sqlite.exec lock_db ~sql:"rollback" ~bind:[||] with _ -> ());
      Sqlite.close lock_db;
      let run =
        Db_worker_effect.bind writes (fun _ ->
            Db_worker_effect.map
              (fun values ->
                Fest.expect |> Fest.equal all_pending_before_release true;
                Fest.expect |> Fest.deep_equal values (List.map Option.some all_keys))
              (Db_worker_effect.all (List.map Idb.get all_keys)))
      in
      promise_finally (promise_of_task run) (fun [@u] () -> restore ()));

  (* cljs db_worker_test.cljs:
     (deftest temp-sqlite-open-failure-removes-allocated-pool ...)
     The cljs test stubs install-temp-storage-pool/sqlite-open/
     remove-storage-pool. LUI's filesystem runtimes have no OPFS pool, so
     the port forces the pooled branch through the narrow Sync_temp_sqlite
     seams and verifies the same resource-cleanup contract. *)
  Fest.Promise.test "temp-sqlite-open-failure-removes-allocated-pool" (fun () ->
      let graph_id = "temp-open-failure" in
      let repo = Sync_temp_sqlite.upload_temp_repo graph_id in
      let open_error = Failure "simulated SQLite open failure" in
      let removed = ref [] in
      let prev_pooled = !Sync_temp_sqlite.pooled_runtime_fn in
      let prev_prepare = !Sync_temp_sqlite.prepare_pool_fn in
      let prev_open = !Sync_temp_sqlite.open_db_pool_fn in
      let prev_remove = !Sync_temp_sqlite.remove_vfs_fn in
      let restore () =
        Sync_temp_sqlite.pooled_runtime_fn := prev_pooled;
        Sync_temp_sqlite.prepare_pool_fn := prev_prepare;
        Sync_temp_sqlite.open_db_pool_fn := prev_open;
        Sync_temp_sqlite.remove_vfs_fn := prev_remove
      in
      Sync_temp_sqlite.pooled_runtime_fn := (fun () -> true);
      Sync_temp_sqlite.prepare_pool_fn := (fun ~name:_ ->
          (* Drop the initial stale-pool cleanup from the count; assertions
             below cover only cleanup after the failed open. *)
          removed := [];
          Db_worker_effect.pure ());
      Sync_temp_sqlite.open_db_pool_fn := (fun ~name:_ ~path:_ -> raise open_error);
      Sync_temp_sqlite.remove_vfs_fn := (fun ~repo ->
          removed := repo :: !removed;
          Db_worker_effect.pure ());
      let run =
        Db_worker_effect.map
          (fun rejected ->
            Fest.expect
            |> Fest.equal
                 (match rejected with
                  | Some exn when exn == open_error -> true
                  | _ -> false)
                 true;
            Fest.expect |> Fest.deep_equal !removed [ repo ])
          (outcome_of_task
             (Db_worker_effect.map ignore
                (Sync_temp_sqlite.create_temp_sqlite_db graph_id)))
      in
      promise_finally (promise_of_task run) (fun [@u] () -> restore ()));

  Fest.test "storage addresses decode persisted JSON arrays" (fun () ->
      List.iter
        (fun (json, expected) ->
           Fest.expect |> Fest.equal (Storage_codec.decode_addresses json = expected) true)
        [ ("[]", []);
          ("[1000001,1000004]", ["1000001"; "1000004"]);
          (" \r\n[ 0, 2147483648 ]\t", ["0"; "2147483648"]);
          (Storage_codec.encode_addresses ["1"; "9007199254740991"],
           ["1"; "9007199254740991"]) ]);

  Fest.test "storage addresses reject malformed arrays" (fun () ->
      List.iter
        (fun json ->
           let rejected =
             try ignore (Storage_codec.decode_addresses json); false
             with Invalid_argument _ -> true
           in
           Fest.expect |> Fest.equal rejected true)
        [""; "1,2"; "[1,]"; "[,1]"; "[x]"; "[-1]"; "[1.5]"; "[01]"; "[1] trailing"]);

  Fest.test "wire helpers" (fun () ->
      let m = Wire.kw_map [ ("a", Wire.int 1) ] in
      Fest.expect |> Fest.equal (Wire.get_exn "a" m |> Wire.as_int) (Some 1);
      let edn =
        Ds_wire.edn_of_transit
          (Wire.Array [ Wire.Keyword "db/add"; Wire.Int (-1); Wire.Keyword "block/name"; Wire.String "x" ])
      in
      Fest.expect |> Fest.equal edn "[:db/add -1 :block/name \"x\"]");

  Fest.test "stale rebase only suppresses missing entity errors" (fun () ->
      let check name ok = if not ok then failwith name in
      let log_rebase_error code =
        let exn = Dispatcher.Exn_info ("rebase", [ Wire.keyword "error", Wire.keyword code ]) in
        Db_tx.log_transact_failed
          [ "db-sync/suppress-stale-rebase-transact-failed-log?", Datascript.Bool true ] [] exn
      in
      let before = Worker_log.entries () in
      log_rebase_error "entity-id/missing";
      check "stale rebase skips missing entity errors" (Worker_log.entries () = before);
      log_rebase_error "transact/unique";
      let after = Worker_log.entries () in
      check "stale rebase logs other errors"
        (after <> before && (List.hd (List.rev after)).message = "transact-failed"));

  Fest.test "dispatcher registers endpoints" (fun () ->
      Worker_core.init ();
      Fest.expect |> Fest.equal (Dispatcher.registered "thread-api/q") true;
      Fest.expect |> Fest.equal (Dispatcher.registered "thread-api/nope") false);

  Fest.test "integer transaction retractions preserve large scalar values" (fun () ->
      List.iter
        (fun timestamp ->
           let conn = Datascript.conn_from_db (Datascript.empty_db ()) in
           Common_util.protect
             ~finally:(fun () -> Db_tx.release_flags conn)
             (fun () ->
                ignore
                  (Db_transact.transact conn
                     [ Wire.kw_map
                         [ "db/id", Wire.Int 1
                         ; "block/title", Wire.String "undo"
                         ; "block/created-at", Wire.Int64 timestamp ] ]
                     []);
                Fest.expect |> Fest.equal
                  (List.exists
                     (fun (d : Datascript.datom) ->
                        d.a = "block/created-at" && d.v = Datascript.Int64 timestamp)
                     (List.of_seq (Datascript.datoms (Datascript.db conn) Datascript.Eavt ~e:1 ())))
                  true;
                ignore
                  (Db_transact.transact conn
                     [ Wire.Array
                         [ Wire.Keyword "db/retract"; Wire.Int 1
                         ; Wire.Keyword "block/created-at"; Wire.Int64 timestamp ]
                     ; Wire.Array
                         [ Wire.Keyword "db/retract"; Wire.Int 1
                         ; Wire.Keyword "block/title"; Wire.String "undo" ] ]
                     []);
                Fest.expect |> Fest.equal
                  (List.of_seq (Datascript.datoms (Datascript.db conn) Datascript.Eavt ~e:1 ()) = [])
                  true))
        [ 1791792912141L; 9007199254740993L ]);

  Fest.Promise.test "end-to-end worker lifecycle" (fun () ->
      let dir = mkdtemp (Filename.concat (tmpdir ()) "dbw-") in
      set_env "LOGSEQ_WORKER_DB_DIR" dir;
      Worker_core.init ();
      promise_of_task (Worker_core.invoke "thread-api/create-or-open-db" (schema_args ()))
      |> Js.Promise.then_ (fun res ->
             Fest.expect |> Fest.equal (contains res "error") false;
             let tx_args =
               Transit_codec.to_string
                 (Wire.Array
                    [
                      Wire.String repo;
                      Wire.Array
                        [
                          Wire.Map
                            [
                              ( Wire.Keyword "block/name", Wire.String "hello" );
                              ( Wire.Keyword "block/title", Wire.String "hello" );
                              ( Wire.Keyword "block/uuid", Wire.Uuid "00000000-0000-0000-0000-000000000099" );
                              ( Wire.Keyword "block/created-at", Wire.Int 1 );
                              ( Wire.Keyword "block/updated-at", Wire.Int 1 );
                              ( Wire.Keyword "block/tags"
                              , Wire.Set [ Wire.Keyword "logseq.class/Page" ] );
                            ];
                        ];
                      Wire.Nil;
                      Wire.Nil;
                    ])
             in
             promise_of_task (Worker_core.invoke "thread-api/transact" tx_args))
      |> Js.Promise.then_ (fun res ->
             (* cljs transact returns nil *)
             Fest.expect |> Fest.equal (contains res "error") false;
             let q_args =
               Transit_codec.to_string
                 (Wire.Array
                    [
                      Wire.String repo;
                      Wire.Array [ Wire.String "[:find ?e :where [?e :block/name \"hello\"]]" ];
                    ])
             in
             promise_of_task (Worker_core.invoke "thread-api/q" q_args))
      |> Js.Promise.then_ (fun res ->
             Fest.expect |> Fest.equal (contains res "error") false;
             Fest.expect |> Fest.equal (contains res "hello" || contains res "[[") true;
             let datoms_args =
               Transit_codec.to_string (Wire.Array [ Wire.String repo; Wire.Keyword "eavt" ])
             in
             promise_of_task (Worker_core.invoke "thread-api/datoms" datoms_args))
      |> Js.Promise.then_ (fun res ->
             Fest.expect |> Fest.equal (contains res "block/name") true;
             promise_of_task
               (Worker_core.invoke "thread-api/close-db"
                  (Transit_codec.to_string (Wire.Array [ Wire.String repo ]))))
      |> Js.Promise.then_ (fun _ -> Js.Promise.resolve ()))

(* Shared_service failure contracts use the real Melange effect scheduler.
   Request tests send their responses through Node's BroadcastChannel API. *)
module Shared_effect = Db_worker_effect

let shared_observe task =
  let outcome = ref None in
  Shared_effect.on_any task
    (fun value -> outcome := Some (Ok value))
    (fun exn -> outcome := Some (Error exn));
  outcome

let shared_await task =
  match !(shared_observe task) with
  | Some (Ok value) -> value
  | Some (Error exn) -> raise exn
  | None -> failwith "shared-service task still pending"

let shared_check condition = Fest.expect |> Fest.equal condition true

let shared_create handler =
  shared_await
    (Shared_service.create_service ~service_name:"failure-contract"
       ~target:(fun _ _ -> Shared_effect.pure Wire.Nil)
       ~on_become_master_handler:handler ~broadcast_data_types:[] ())

let shared_master handler ready =
  let channel = Broadcast_channel.create (Uuid_gen.uuid ()) in
  let task =
    try
      Shared_service.on_become_master ~master_client_id:"test-master"
        ~service_name:"failure-contract" ~common_channel:channel
        ~target:(fun _ _ -> Shared_effect.pure Wire.Nil)
        ~on_become_master_handler:handler ~status_ready:ready ()
    with exn -> Broadcast_channel.close channel; raise exn
  in
  Broadcast_channel.close channel;
  task

let () =
  List.iter
    (fun (name, start) ->
       Fest.test ("shared-service " ^ name ^ " ready success is synchronous") (fun () ->
           let calls = ref 0 in
           let ready = start (fun _ -> incr calls; Shared_effect.pure ()) in
           shared_check (!calls = 1);
           shared_check (!(shared_observe ready) = Some (Ok ())));
       Fest.test ("shared-service " ^ name ^ " ready rejects effect failure") (fun () ->
           let failure = Failure "initialization failed" in
           let ready = start (fun _ -> Shared_effect.error failure) in
           shared_check (!(shared_observe ready) = Some (Error failure)));
       Fest.test ("shared-service " ^ name ^ " ready rejects synchronous throw") (fun () ->
           let failure = Failure "initialization threw" in
           let ready = start (fun _ -> raise failure) in
           shared_check (!(shared_observe ready) = Some (Error failure)));
       Fest.test ("shared-service " ^ name ^ " deferred ready success") (fun () ->
           let init, resolver = Shared_effect.wait () in
           let ready = start (fun _ -> init) in
           let outcome = shared_observe ready in
           shared_check (!outcome = None);
           Shared_effect.wakeup resolver ();
           shared_check (!outcome = Some (Ok ())));
       Fest.test ("shared-service " ^ name ^ " deferred ready failure reaches all observers") (fun () ->
           let init, resolver = Shared_effect.wait () in
           let ready = start (fun _ -> init) in
           let first = shared_observe ready in
           let second = shared_observe ready in
           let failure = Failure "deferred initialization failed" in
           shared_check (!first = None && !second = None);
           Shared_effect.reject resolver failure;
           shared_check (!first = Some (Error failure) && !second = Some (Error failure));
           Shared_effect.wakeup resolver ();
           shared_check (!first = Some (Error failure))))
    [ "node", (fun handler -> (shared_create handler).Shared_service.status_ready)
    ; "browser master", (fun handler ->
          let ready, resolver = Shared_effect.wait () in
          ignore (shared_master handler resolver);
          ready)
    ];
  Fest.test "shared-service new service after failed initialization" (fun () ->
      let failure = Failure "first initialization failed" in
      let first = shared_create (fun _ -> Shared_effect.error failure) in
      let second = shared_create (fun _ -> Shared_effect.pure ()) in
      shared_check (!(shared_observe first.status_ready) = Some (Error failure));
      shared_check (!(shared_observe second.status_ready) = Some (Ok ())));
  Fest.test "shared-service proxy returns synchronous target throw as effect failure" (fun () ->
      let failure = Failure "target threw" in
      let service = shared_await
          (Shared_service.create_service ~service_name:"proxy-failure"
             ~target:(fun _ _ -> raise failure)
             ~on_become_master_handler:(fun _ -> Shared_effect.pure ())
             ~broadcast_data_types:[] ()) in
      shared_check (!(shared_observe (service.proxy [])) = Some (Error failure)))

let shared_request id =
  Wire.Map
    [ Wire.String "type", Wire.String "request"
    ; Wire.String "id", Wire.Int id
    ; Wire.String "method", Wire.String "remoteInvoke"
    ; Wire.String "args", Wire.Array [Wire.String "thread-api/failure-probe"] ]

let shared_request_test name target expected =
  Fest.Promise.test ("shared-service response " ^ name) (fun () ->
      let channel_name = Uuid_gen.uuid () in
      let sender = Broadcast_channel.create channel_name in
      let receiver = Broadcast_channel.create channel_name in
      let received, resolver = Shared_effect.wait () in
      let messages = ref [] in
      let listener = Broadcast_channel.add_message_listener receiver (fun response ->
          messages := response :: !messages;
          if List.length !messages = 2 then Shared_effect.wakeup resolver ()) in
      let close () =
        Broadcast_channel.remove_message_listener receiver listener;
        Broadcast_channel.close receiver;
        Broadcast_channel.close sender;
        Shared_effect.pure () in
      let calls = ref 0 in
      let handler = Shared_service.create_on_request_handler sender (fun method_name args ->
          incr calls;
          shared_check (method_name = "remoteInvoke");
          shared_check (args = [Wire.String "thread-api/failure-probe"]);
          target ()) in
      let test =
        try
          (* Repeated requests each receive a response, even with the same id. *)
          handler (shared_request 7);
          shared_check (!calls = 1);
          handler (shared_request 7);
          shared_check (!calls = 2);
          Shared_effect.bind (Shared_effect.timeout received 1000.) (fun () ->
              List.iter (fun response ->
                  shared_check (Option.bind (Wire.get "id" response) Wire.as_int = Some 7);
                  shared_check (Wire.get "type" response = Some (Wire.String "response"));
                  shared_check (Wire.get "method-key" response = Some (Wire.String "thread-api/failure-probe"));
                  let result, error = expected in
                  shared_check (Wire.get "result" response = Some result);
                  shared_check (Wire.get "error" response = Some error)) !messages;
              Shared_effect.pure ())
        with exn -> Shared_effect.error exn in
      promise_of_task (Shared_effect.finally test close))

let () =
  let result = Wire.String "ok" in
  let failure = Failure "endpoint failed" in
  let error = Shared_service.error_to_wire failure in
  shared_request_test "synchronous success" (fun () -> Shared_effect.pure result)
    (result, Wire.Nil);
  shared_request_test "synchronous throw" (fun () -> raise failure)
    (Wire.Nil, error);
  shared_request_test "already rejected effect" (fun () -> Shared_effect.error failure)
    (Wire.Nil, error);
  shared_request_test "deferred success" (fun () ->
      let task, resolver = Shared_effect.wait () in
      ignore (Js.Global.setTimeout ~f:(fun () -> Shared_effect.wakeup resolver result) 0
                : Js.Global.timeoutId);
      task) (result, Wire.Nil);
  shared_request_test "deferred failure" (fun () ->
      let task, resolver = Shared_effect.wait () in
      ignore (Js.Global.setTimeout ~f:(fun () -> Shared_effect.reject resolver failure) 0
                : Js.Global.timeoutId);
      task) (Wire.Nil, error);
  Fest.test "shared-service replay rejects synchronous endpoint throws and continues" (fun () ->
      let rejected = ref [] in
      let resolved = ref [] in
      let failure = Failure "replayed endpoint threw" in
      let entry args =
        { Shared_service.method_name = "remoteInvoke"; args
        ; resolve_fn = (fun value -> resolved := value :: !resolved)
        ; reject_fn = (fun value -> rejected := value :: !rejected) } in
      Shared_service.requests_in_flight :=
        [ 1, entry [Wire.String "fail"]; 2, entry [Wire.String "ok"] ];
      let run () =
           Shared_service.re_requests_in_flight_on_master (fun _ args ->
               if args = [Wire.String "fail"] then raise failure
               else Shared_effect.pure (Wire.String "ok"));
           shared_check (!rejected = [Shared_service.error_to_wire failure]);
           shared_check (!resolved = [Wire.String "ok"]);
           Shared_service.re_requests_in_flight_on_master (fun _ _ -> failwith "request replayed twice")
      in
      try run (); Shared_service.clear_old_service ()
      with exn -> Shared_service.clear_old_service (); raise exn)


let () =
  Fest.test "shared-service slave registration failure rejects ready" (fun () ->
      let common = Broadcast_channel.create (Uuid_gen.uuid ()) in
      Broadcast_channel.close common;
      let ready, resolver = Shared_effect.wait () in
      let initialization = Shared_effect.bind (Shared_effect.pure ()) (fun () ->
          Shared_service.on_become_slave ~slave_client_id:"failed-slave"
            ~service_name:"registration-failure" ~common_channel:common
            ~broadcast_data_types:[] ~replay_pending:(ref false) ~status_ready:resolver ()) in
      let outcome = !(shared_observe ready) in
      let task_outcome = !(shared_observe initialization) in
      Shared_service.clear_old_service ();
      shared_check (match outcome, task_outcome with
          | Some (Error first), Some (Error second) -> first = second
          | _ -> false))


let () =
  List.iter (fun (name, run) ->
      Fest.test ("temporary batch preserves exception: " ^ name) (fun () ->
          let conn = Datascript.conn_from_db (Datascript.empty_db ()) in
          let original = Failure ("batch-sentinel-" ^ name) in
          let captured = ref None in
          let fail temp = captured := Some temp; raise original in
          let raised = try run conn fail; None with exn -> Some exn in
          Fest.expect |> Fest.equal (match raised with Some exn -> exn == original | None -> false) true;
          Fest.expect |> Fest.equal
            (match !captured with
             | Some temp -> not (List.exists (fun (candidate, _) -> candidate == temp) !Db_tx.conn_flags_list)
             | None -> false) true;
          Db_tx.release_flags conn))
    [ "db-tx", (fun conn f -> ignore (Db_tx.batch_transact_with_temp_conn conn f))
    ; "db-transact", (fun conn f -> ignore (Db_transact.batch_transact_with_temp_conn conn [] f))
    ; "sync-apply", (fun conn f -> ignore (Sync_replay.batch_transact_with_temp_conn_impl conn [] f ())) ]

let () =
  Fest.test "Nodes folds accents in indexed body text only for folded lookup" (fun () ->
      let body = {js|Body Café|js} in
      Fest.expect |> Fest.equal (Search_index.search_index_normalize body) "Body Cafe";
      Fest.expect |> Fest.equal (Search_fuzzy.search_normalize true body) "body cafe";
      Fest.expect |> Fest.equal (Search_fuzzy.search_normalize false body) {js|body café|js});
  let marked s = Search_index.snippet_highlight_start ^ s ^ Search_index.snippet_highlight_end in
  List.iter
    (fun (name, title, query, expected) ->
       Fest.test ("search snippet preserves Unicode: " ^ name) (fun () ->
           Fest.expect |> Fest.equal
             (Search_index.ensure_highlighted_snippet None (Some title) query)
             (Some expected)))
    [ "mixed Chinese and English",
      {js|Repro · 列边界拖拽热区过窄，难以命中，光标反馈弱|js}, "repro",
      marked "Repro" ^ {js| · 列边界拖拽热区过窄，难以命中，光标反馈弱|js}
    ; "Chinese query", {js|今天学习中文|js}, {js|中文|js}, {js|今天学习|js} ^ marked {js|中文|js}
    ; "accented text and emoji", {js|Repro · café 😀 中文|js}, "repro",
      marked "Repro" ^ {js| · café 😀 中文|js}
    ; "expanding case after adjacent Latin characters",
      {js|Ã©İ|js}, {js|©|js}, {js|Ã|js} ^ marked {js|©|js} ^ {js|İ|js}
    ; "multiple original spans after astral characters and case expansion",
      ((unicode_sample "highlight_prefix") ^ "One " ^ (unicode_sample "e_nfd") ^ {js| TWO 中|js}), "one two",
      (unicode_sample "highlight_prefix") ^ marked "One" ^ (" " ^ (unicode_sample "e_nfd") ^ " ") ^ marked "TWO" ^ {js| 中|js}
    ; "expanded case after an astral character",
      {js|😀中İx|js}, "x", {js|😀中İ|js} ^ marked "x"
    ; "two terms in one expanded letter",
      {js|İ|js}, {js|i \u0307|js}, marked {js|İ|js}
    ; "partial surrogate hit after case expansion",
      {js|İ😀|js}, Js.String.fromCharCode 0xd83d, {js|İ|js} ^ marked {js|😀|js}
    ; "astral query", {js|中文 😀 search|js}, {js|😀|js}, {js|中文 |js} ^ marked {js|😀|js} ^ " search" ];
  Fest.test "search snippets preserve Chinese in a distant match window" (fun () ->
      let title = String.concat "" (List.init 300 (fun _ -> {js|中|js})) ^ {js| target 中文内容|js} in
      let actual = Option.get (Search_index.ensure_highlighted_snippet None (Some title) "target") in
      Fest.expect |> Fest.equal (contains actual (marked "target" ^ {js| 中文内容|js})) true;
      Fest.expect |> Fest.equal (contains actual {js|中|js}) true;
      Fest.expect |> Fest.equal (contains actual {js|ï|js}) false);
  Fest.test "bare tags resolve at the end of titles and beside ideographic commas" (fun () ->
      let replace text = Db_content.replace_tag_ref ~caseless:false text "Red" "id" in
      Fest.expect |> Fest.equal (replace "#Red") "#[[id]]";
      Fest.expect |> Fest.equal (replace "#Blue #Red") "#Blue #[[id]]";
      Fest.expect |> Fest.equal (replace {js|🚀 #Red、#Red|js}) {js|🚀 #[[id]]、#[[id]]|js};
      Fest.expect |> Fest.equal (replace {js|#Red、#Red #Red|js}) {js|#[[id]]、#[[id]] #[[id]]|js};
      Fest.expect |> Fest.equal (replace "#Reddish") "#Reddish");
  Fest.test "tag token boundaries exclude nested code and adjacent quotes" (fun () ->
      let replace text = Db_content.replace_tag_ref ~caseless:false text "Red" "id" in
      let rewrite text = Gp_block.map_tag_tokens text replace in
      Fest.expect |> Fest.equal (rewrite {js|🚀 "#Red、#Red"|js}) {js|🚀 "#[[id]]、#[[id]]"|js};
      List.iter (fun delimiter ->
          let code = delimiter ^ {js|`foo、#Red、bar`|js} ^ delimiter in
          Fest.expect |> Fest.equal (rewrite ({js|🚀 #Red、#Red |js} ^ code))
            ({js|🚀 #[[id]]、#[[id]] |js} ^ code))
        ["**"; "*"; "~~"]);
  Fest.test "title references preserve UTF-16 boundaries and unresolved tags" (fun () ->
      let id = "11111111-1111-1111-1111-111111111111" in
      let missing = "[[22222222-2222-2222-2222-222222222222]]" in
      let link = "[[" ^ id ^ "]]" in
      let input = {js|🚀#|js} ^ link ^ link ^ missing ^ {js|尾|js} in
      let title = {js|🌳中文|js} in
      let expected = {js|🚀#🌳中文[[🌳中文]]|js} ^ missing ^ {js|尾|js} in
      let refs = [id, title] in
      Fest.expect |> Fest.equal
        (Db_content.replace_title_refs_once input (fun uuid -> List.assoc_opt uuid refs)) expected;
      Fest.expect |> Fest.equal (Search_index.replace_title_refs_once input refs) expected);
  Fest.test "UTF-16 cursor preserves JavaScript units and lone surrogates" (fun () ->
      let expected = [|0x61; 0xd83d; 0xde00; 0x301; 0xdc00; 0x4e2d; 0xd800|] in
      let text = Array.to_list expected |> List.map Js.String.fromCharCode |> String.concat "" in
      let cursor = Worker_text.make_unit_cursor text in
      Array.iter (fun unit ->
          Fest.expect |> Fest.equal (Worker_text.next_unit cursor) unit) expected;
      Fest.expect |> Fest.equal (Worker_text.next_unit cursor) (-1);
      Fest.expect |> Fest.equal cursor.units_read (Array.length expected));
  Fest.test "fuzzy search distinguishes Chinese text and counts astral characters" (fun () ->
      Fest.expect |> Fest.equal (Search_fuzzy.utf16_length {js|中文😀|js}) 4;
      Fest.expect |> Fest.equal
        (Search_fuzzy.score {js|中文|js} {js|中文|js} > Search_fuzzy.score {js|中文|js} {js|另一段文字|js}) true);
  Fest.test "indexed search returns the original Chinese block text" (fun () ->
      let open Datascript in
      let page_uuid = "00000000-0000-4000-8000-000000000101" in
      let block_uuid = "00000000-0000-4000-8000-000000000102" in
      let title = {js|Repro · 列边界拖拽热区过窄，难以命中，光标反馈弱|js} in
      let conn = Datascript.conn_from_db (Datascript.empty_db ~schema:(Db_schema.schema ()) ()) in
      let scalar a v = a, One_value v in
      ignore (Datascript.transact_conn conn
        [ Entity { db_id = Some (Entity_id 1); attrs =
            [ scalar "block/uuid" (Uuid page_uuid); scalar "block/name" (String "search")
            ; scalar "block/title" (String "Search") ] }
        ; Entity { db_id = Some (Entity_id 2); attrs =
            [ scalar "block/uuid" (Uuid block_uuid); scalar "block/title" (String title)
            ; scalar "block/page" (Ref 1); scalar "block/parent" (Ref 1)
            ; scalar "block/order" (String "a0") ] } ]);
      let db = Sqlite.open_db ~path:":memory:" in
      Common_util.protect ~finally:(fun () -> Sqlite.close db) (fun () ->
          Search_index.create_tables_and_triggers db;
          Search_index.upsert_blocks db
            [ Search_index.mk_index_item ~id:block_uuid ~page:page_uuid ~title () ];
          let result = Search_index.search_blocks ~conn ~search_db:(Some db)
              ~vector_index:None ~q0:"repro" ~opts:Search_index.default_opts in
          let rows = match result with
            | Search_index.Rows rows | Search_index.Rows_with_count (rows, _) -> rows in
          Fest.expect |> Fest.equal
            (List.map (fun row -> List.assoc_opt "block/title" row) rows
             = [ Some (String (marked "Repro" ^ {js| · 列边界拖拽热区过窄，难以命中，光标反馈弱|js})) ]) true));

  (* Chinese graph create POSTs JSON. Http.send must emit UTF-8 for every
     script; snapshot/asset byte bodies stay one byte per char. *)
  Fest.Promise.test "graph-create JSON is UTF-8 and byte bodies stay bytes" (fun () ->
      let module Probe = struct
        type server
        type req
        type res

        external create_server : (req -> res -> unit [@u]) -> server
          = "createServer" [@@mel.module "http"]

        external listen : server -> int -> string -> (unit -> unit [@u]) -> unit
          = "listen" [@@mel.send]

        external address : server -> < port : int > Js.t = "address" [@@mel.send]
        external close : server -> (unit -> unit [@u]) -> unit = "close" [@@mel.send]
        external req_on : req -> string -> ('a -> unit [@u]) -> unit = "on" [@@mel.send]
        external res_end : res -> string -> unit = "end" [@@mel.send]
        external as_buffer : 'a -> Node.Buffer.t = "%identity"
        external buf_concat : Node.Buffer.t array -> Node.Buffer.t = "concat"
          [@@mel.scope "Buffer"]
        external buf_from : string -> string -> Node.Buffer.t = "from"
          [@@mel.scope "Buffer"]
        external buf_to_string : Node.Buffer.t -> string -> string = "toString"
          [@@mel.send]
      end in
      let hex_of chunks =
        let buf = Probe.buf_concat (Array.of_list (List.rev chunks)) in
        Probe.buf_to_string buf "hex"
      in
      let utf8_hex s = Probe.buf_to_string (Probe.buf_from s "utf8") "hex" in
      let received = ref "" in
      let server =
        Probe.create_server (fun [@u] req res ->
            let chunks = ref [] in
            Probe.req_on req "data" (fun [@u] c ->
                chunks := Probe.as_buffer c :: !chunks);
            Probe.req_on req "end" (fun [@u] (_ : Js.Json.t) ->
                received := hex_of !chunks;
                Probe.res_end res "{\"ok\":true}"))
      in
      let name = {js|中文明文 café مرحبا 😀|js} in
      let json_body =
        Json_codec.encode
          (Wire.Map
             [ Wire.Keyword "graph-name", Wire.String name
             ; Wire.Keyword "schema-version", Wire.String "4b5"
             ; Wire.Keyword "graph-e2ee?", Wire.Bool false ])
      in
      let byte_body = String.make 1 (Char.chr 0xff) ^ String.make 1 (Char.chr 0x0e) ^ "AB" in
      let prev_fetch = !Sync_deps.fetch_json in
      let prev_auth = !Sync_util.auth_token_fn in
      Sync_deps.fetch_json := Some Sync_util.fetch_json_default;
      Sync_util.auth_token_fn := (fun () -> Some "token");
      let restore () =
        Sync_deps.fetch_json := prev_fetch;
        Sync_util.auth_token_fn := prev_auth;
        Probe.close server (fun [@u] () -> ())
      in
      let finish p = promise_finally p (fun [@u] () -> restore ()) in
      let listen_port () =
        Js.Promise.make (fun ~resolve ~reject:_ ->
            Probe.listen server 0 "127.0.0.1" (fun [@u] () ->
                resolve (Probe.address server)##port [@u]))
      in
      let post_json port =
        let url = Printf.sprintf "http://127.0.0.1:%d/graphs" port in
        promise_of_task
          (Sync_util.fetch_json url ~meth:"POST"
             ~headers:[ ("content-type", "application/json") ]
             ~body:json_body ())
      in
      let post_bytes port =
        promise_of_task
          (Sync_util.fetch_json
             (Printf.sprintf "http://127.0.0.1:%d/snapshot" port)
             ~meth:"POST"
             ~headers:
               [ ("content-type", "application/transit+json")
               ; ("content-encoding", "gzip") ]
             ~body:byte_body ())
      in
      finish
        (listen_port ()
         |> Js.Promise.then_ (fun port ->
                post_json port
                |> Js.Promise.then_ (fun _parsed ->
                       Fest.expect |> Fest.equal !received (utf8_hex json_body);
                       Fest.expect |> Fest.equal (contains !received "e6988e") true;
                       Fest.expect |> Fest.equal (contains !received "f09f9880") true;
                       received := "";
                       post_bytes port)
         |> Js.Promise.then_ (fun _parsed ->
                Fest.expect |> Fest.equal !received "ff0e4142";
                Js.Promise.resolve ()))))
