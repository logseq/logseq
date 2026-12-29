(* Pure-logic unit tests for deps/ui, compiled by Melange and run under
   node: node _build/default/test/ui_test/test/ui_test/test_main.js *)

open Test_check

let () = Layout_model_test.force

(* pin the suite to a macOS platform string — decorate_binding renders
   mod as ⌘ on mac and ctrl elsewhere; node's real navigator.platform
   reports the host OS, making the check host-dependent *)
let () =
  [%mel.raw
    "Object.defineProperty(globalThis.navigator,'platform',{value:'MacIntel'})"]

(* The Node host has an in-memory clipboard, not an operating-system clipboard. *)
let () =
  [%mel.raw {|(() => {
    let text = "";
    Object.defineProperty(globalThis.navigator, "clipboard", {writable: true, configurable: true, value: {
      writeText(value) { text = value; globalThis.__luiTestClipboardText = value; return Promise.resolve(); },
      readText() { return Promise.resolve(text); }
    }});
    globalThis.__luiTestClipboardText = "";
  })()|}]

let test_clipboard_text () : string =
  [%mel.raw "globalThis.__luiTestClipboardText || ''"]

let () = Platform_web.install ~request_flush:Runtime.flush ~dom:Ui_dom_web.ops ~timers:Ui_dom_web.timers ~files:Ui_dom_web.files

(* Regression harness for layout scroll restoration: the scroller clamps like
   a short DOM page, while timers are pumped manually so the stale retry runs
   at the exact navigation boundary. *)
let test_layout_scroll_restore_retry () =
  let module L = Layout_model in
  let initial = L.of_page (L.Page "short") in
  let layout = L.set_scroll initial (L.active initial).focus 720. in
  let scheduler = Signal.scheduler () in
  let st =
    { Layout_state.layout = Signal.state scheduler layout
    ; preview = Signal.state scheduler None
    ; canvas_width = Signal.state scheduler 0
    ; gen = Signal.state scheduler 0
    ; repo = None
    ; last_synced_route = None
    ; enabled = true
    ; restore_pending = false
    ; persisted_layout = layout
    }
  in
  let scroller = Stub_dom.make_element "div" in
  let scroll = ref 0. and scroll_max = ref 0. in
  let descriptor = Js.Json.object_ (Js.Dict.empty ()) in
  Stub_dom.set_field descriptor "configurable" true;
  Stub_dom.set_field descriptor "get" (fun () -> !scroll);
  Stub_dom.set_field descriptor "set"
    (fun v -> scroll := Float.max 0. (Float.min v !scroll_max));
  Stub_dom.define_prop scroller "scrollTop" descriptor;
  Stub_dom.set_field scroller "clientHeight" 200.;
  Stub_dom.set_field scroller "scrollHeight" 500.;
  scroll_max := 300.;
  let document = Stub_dom.document () and window = Stub_dom.window () in
  let previous_by_id : string -> Js.Json.t = Stub_dom.get_field document "getElementById" in
  let previous_timeout : (unit -> unit) -> int -> int = Stub_dom.get_field window "setTimeout" in
  let pending = Queue.create () and delay = ref None in
  Stub_dom.set_field document "getElementById"
    (fun id -> if id = "main-content-container" then scroller else previous_by_id id);
  Stub_dom.set_field window "setTimeout"
    (fun f ms ->
      delay := Some ms;
      Queue.add f pending;
      Queue.length pending);
  let previous_hash = Ui_services.nav_hash () in
  let restore () =
    Ui_services.nav_replace_hash previous_hash;
    Stub_dom.set_field document "getElementById" previous_by_id;
    Stub_dom.set_field window "setTimeout" previous_timeout
  in
  let run_timer () = (Queue.take pending) () in
  Fun.protect
    ~finally:restore
    (fun () ->
      Ui_services.nav_replace_hash "#/page/short";
      Layout_state.pane_loaded st (L.active layout).focus;
      check "loading the main pane cache does not compete with route restoration"
        (Queue.is_empty pending);
      Layout_state.route_committed st (Model.Page "short");
      check "the committed route restores on the next turn" (!delay = Some 0);
      run_timer ();
      check "a short page backs off between retries" (!delay = Some 60);
      check "the growing page never jumps to a partial bottom"
        ((Stub_dom.get_field scroller "scrollTop" : float) = 0.);
      scroll_max := 1000.;
      Stub_dom.set_field scroller "scrollHeight" 1200.;
      run_timer ();
      check "a ready page lands on the saved offset" (!scroll = 720.);
      scroll := 0.;
      Stub_dom.set_field scroller "scrollHeight" 500.;
      Layout_state.route_committed st (Model.Page "short");
      run_timer ();
      Stub_dom.set_field scroller "scrollHeight" 1200.;
      Ui_services.nav_replace_hash "#/page/long?anchor=ls-block-b";
      Layout_state.sync_pane_from_route st (Model.Page "long");
      run_timer ();
      check "a stale scroll retry cannot cross into another visit"
        ((Stub_dom.get_field scroller "scrollTop" : float) = 0.);
      scroll := 120.;
      Layout_state.route_committed st (Model.Page "long");
      check "a fresh deep link leaves the anchor reveal in control" (Queue.is_empty pending);
      Layout_state.route_committed ~context:Layout_state.Stored_position st (Model.Page "long");
      run_timer ();
      check "returning to a stored anchor restores an intentional zero" (!scroll = 0.))

let () = test_layout_scroll_restore_retry ()

(* Graph switching reuses the target graph's saved leaf as its destination.
   The chooser itself is not graph content: restoring it would send every
   row click straight back to All graphs. *)
let test_all_graphs_not_initial_destination () =
  let module L = Layout_model in
  let layout = L.of_page (L.Screen All_graphs) in
  let scheduler = Signal.scheduler () in
  let st =
    { Layout_state.layout = Signal.state scheduler layout
    ; preview = Signal.state scheduler None
    ; canvas_width = Signal.state scheduler 0
    ; gen = Signal.state scheduler 0
    ; repo = None
    ; last_synced_route = None
    ; enabled = true
    ; restore_pending = false
    ; persisted_layout = layout
    }
  in
  check "all graphs is not an initial graph destination"
    (Layout_state.current_hash ~initial:true st = None);
  check "the visible all graphs pane still owns its explicit hash"
    (Layout_state.current_hash st = Some "#/graphs")

let () = test_all_graphs_not_initial_destination ()

(* Consume the native benchmark's Transit rows through the palette's actual
   visibility and grouping logic. Only selectable node UUIDs are scored. *)
let () =
  if [%mel.raw "process.argv.includes('--search-baseline')"] then begin
    let module C = Cmdk_state in
    C.services_ref := Some (Cmdk_host.services ());
    let input : string = [%mel.raw "require('node:fs').readFileSync(0, 'utf8')"] in
    let replay line =
      match String.split_on_char '\t' line with
      | [key; q; scope; backend; payload] ->
          let result = Transit.of_string payload in
          let source_rows =
            Option.get (Wire.get result "items") |> Wire.elems |> List.filter (C.keep_cmdk_row q)
          in
          let total = Option.get (Wire.map_get_int result "matched-count") in
          let items = List.mapi (fun i row -> C.item_of_row row i) source_rows in
          let filter = if scope = "" then None else Some C.G_current_page in
          let view = { C.initial_view with input = q; open_ = true; filter } in
          let groups = C.group_order ~source_rows view q items total in
          let visible =
            C.flat_items { view with groups } |> Array.to_list
            |> List.filter_map (fun (item : C.item) ->
                match item.act with
                | C.Open_page id | C.Open_block id -> Some id
                | _ -> None)
          in
          String.concat "\t" [key; backend; String.concat "," visible]
      | _ -> failwith "invalid search baseline input"
    in
    let write : string -> unit = [%mel.raw "s => require('node:fs').writeFileSync(1, s)"] in
    String.split_on_char '\n' input |> List.filter ((<>) "") |> List.map replay
    |> String.concat "\n" |> write;
    [%mel.raw "process.exit(0)"]
  end

let () =
  let text = {js|中😀|js} in
  let escaped = {|"\u4e2d\ud83d\ude00"|} in
  check "command history decodes escaped Unicode" (Cmdk_json.decode escaped = Cmdk_json.Str text);
  check "layout decodes escaped Unicode" (Layout_json.parse escaped = Some (`String text));
  check "layout rejects an unmatched surrogate" (Layout_json.parse {|"\ud83d\u0041"|} = None);
  eqs "collaborator initials preserve a ZWJ sequence" {js|👩‍💻|js}
    (Collaborators.initials {js|👩‍💻 Li|js});
  eqs "collaborator colors match uniqolor for UTF-16 surrogate pairs" "#90e28350"
    (Collaborators.uuid_color text);
  let prefix = String.make 25 'a' in
  eqs "tab clipping preserves an astral character at the cutoff"
    (prefix ^ {js|😀…|js})
    (Layout_view.truncate_title (prefix ^ {js|😀|js} ^ String.make 30 'b'))

let () =
  let page = "be420d00-51e9-4719-8e53-184df8ade682" in
  let block = "bf420d00-51e9-4719-8e53-184df8ade682" in
  let lookup id =
    if id = page then Some {js|路线图😀|js}
    else if id = block then Some ("Review [[" ^ page ^ "]]")
    else None in
  eqs "tab tooltip resolves page, tag and nested block references"
    {js|Review 路线图😀 · #路线图😀 · 路线图😀|js}
    (Layout_view.display_title lookup
      ("((" ^ block ^ "))" ^ {js| · #[[|js} ^ page ^ {js|]] · |js} ^ page));
  eqs "block labels use readable reference names and preserve literal code"
    {js|See 中😀x and `[[literal]]` [[unfinished|js}
    (Layout_view.block_label {js|See [[中😀x]] and `[[literal]]` [[unfinished|js});
  eqs "block labels still resolve stored IDs" {js|See 路线图😀|js}
    (Layout_view.display_title lookup (Layout_view.block_label ("See [[" ^ page ^ "]]")));
  eqs "unresolved references never expose raw IDs" {js|See …|js}
    (Layout_view.display_title (fun _ -> None) ("See [[" ^ page ^ "]]"));
  eqs "cyclic references terminate" {js|…|js}
    (Layout_view.display_title (fun _ -> Some block) block);
  let lookups = ref 0 in
  let repeat id =
    incr lookups;
    let next = (String.sub id 0 35) ^ string_of_int (1 + int_of_string (String.sub id 35 1)) in
    Some (String.concat " " (List.init 6 (fun _ -> next))) in
  ignore (Layout_view.display_title repeat "be420d00-51e9-4719-8e53-184df8ade680");
  check "repeated nested references have a shared expansion budget" (!lookups <= 128)

let () = Shared_ui_regression_test.mounted_property_value_refresh ~profile:Logseq_el.web_profile

(* document listeners attach through the services dom channel, so they
   can only go up after Platform_web.install *)
let () = Editor_keys.install_once ()
let () = Ui_dom_web_regression_test.run ()
let () = Test_lui_apply.test_icon_palette_search_lifecycle ()
let () = Test_lui_apply.test_quick_add_retained_store ()
let () = Test_lui_apply.test_internal_link_targets ()
let () = Test_lui_apply.test_menu_document_keyboard ()
let () = Theme_web_test.run ()

let () =
  check "Zotero file URLs encode UTF-8 under Melange"
    (Render_inline.zotero_file_url {js|C:\\Zotero\\é #.pdf|js}
     = "file:///C:/Zotero/%C3%A9%20%23.pdf")

let () =
  check "HTML sanitizer removes executable surfaces"
    (Render_html_safety.sanitize_attrs ~tag:"iframe"
       [ "srcdoc", "<script>alert(1)</script>"
       ; "src", "java&#115cript:alert(1)"
       ; "onload", "alert(1)" ]
     = []
    && Render_html_safety.sanitize_attrs ~tag:"img"
         [ "src", "data:image/png;base64,AAAA"; "alt", "safe" ]
       = [ "src", "data:image/png;base64,AAAA"; "alt", "safe" ]
    && Render_html_safety.sanitize_attrs ~tag:"svg"
         [ "viewBox", "0 0 10 10" ]
       = [ "viewBox", "0 0 10 10" ]
    && Render_html_safety.sanitize_attrs ~tag:"iframe"
         [ "SRC", "https://example.com/embed" ]
       = [ "src", "https://example.com/embed" ]
    && Render_html_safety.sanitize_attrs ~tag:"img"
         [ "src", "  data:image/png;base64,AAAA  " ]
       = [ "src", "  data:image/png;base64,AAAA  " ]
    && Logseq_el.attrs_json [ "title", "a\rb" ] = "{\"title\":\"a\\rb\"}"
    && not (Render_html_safety.allowed_tag "script"))

let () =
  let install_emoji_data : unit -> unit = [%mel.raw
    "function () { window.__emojiData = require('@emoji-mart/data') }"] in
  install_emoji_data ();
  let emoji_tokens source =
    List.filter
      (fun (tok : Render_inline.span_tok) ->
        match tok.tok_spec with
        | Render_inline.Rs_atomic (_, "ed-emoji") -> true
        | _ -> false)
      (Render_inline.match_tokens source)
  in
  check "numeric clock fragments are not inline emoji tokens"
    (emoji_tokens "zz71typed time 12:44:15 end" = []
    && emoji_tokens "01:02:03 middle 12:44:15" = []);
  check "unknown shortcodes remain source text"
    (emoji_tokens "unknown :notarealemoji71: end" = []
    && Render_inline.plain_text "unknown :notarealemoji71: end" = Some "unknown :notarealemoji71: end"
    && Render_inline.plain_text "underscored :_draft_: end" = Some "underscored :_draft_: end");
  check "valid emoji ids and aliases remain inline emoji tokens"
    (List.length (emoji_tokens "valid :smile: numeric :100: alias :thumbsup:") = 3)

let () =
  check "Hours that overflow seconds produce no timestamp"
    (Render_inline.parse_timestamp
       (string_of_int (max_int / 3600 + 1) ^ ":00:00") = None);
  check "Hours outside the integer range produce no timestamp"
    (Render_inline.parse_timestamp "999999999999999999999:00:00" = None);
  let clock_at_limit offset =
    let remainder = max_int mod 3600 + offset in
    Printf.sprintf "%d:%02d:%02d" (max_int / 3600) (remainder / 60) (remainder mod 60)
  in
  check "The largest representable clock timestamp is accepted"
    (Render_inline.parse_timestamp (clock_at_limit 0) = Some max_int);
  check "A clock timestamp with overflowing minutes and seconds is rejected"
    (Render_inline.parse_timestamp (clock_at_limit 1) = None);
  check "Clock timestamp fields still reject out-of-range minutes"
    (Render_inline.parse_timestamp "01:60:00" = None);
  check "Clock timestamps still convert to seconds"
    (Render_inline.parse_timestamp "01:02:03" = Some 3723)

let () =
  List.iter (fun (email,expected) ->
    check ("email masking preserves complete Unicode graphemes: " ^ email)
      (Page_menu.mask_email email=expected))
    ["","";"a","a";"@..","@..";
     "test@example.com","t***@*******.**m";
     {js|é@ab.c|js},{js|é@**.c|js};
     {js|中文@例子.测试|js},{js|中*@**.*试|js};
     {js|😀中@é.文|js},{js|😀*@*.文|js};
     {js|éx@aa.ź|js},{js|é*@**.ź|js};
     {js|👩‍💻x@a.z|js},{js|👩‍💻*@*.z|js};
     {js|🇨🇳x@a.z|js},{js|🇨🇳*@*.z|js}]

(* tests exercising model-derived readers stub the live model through
   Runtime.read_model *)
let model_stub = ref Model.initial

let () = Runtime.read_model := (fun () -> !model_stub)

let set_page p = model_stub := { !model_stub with Model.route_page = p }

let set_journals js =
  model_stub := { !model_stub with Model.journals = js }

let set_route r = model_stub := { !model_stub with Model.route = r }

let test_dollar_autopair () =
  List.iter (fun (name, before, at, after, caret) ->
    let model = Edit_model.select (Edit_model.create before) ~anchor:at ~focus:at in
    let result = Editor_keys.insert_autopair model "$" in
    check name (result.source = after && result.caret = caret
                && not (Edit_model.has_selection result)))
    [ "a dollar starts an inline pair", "", 0, "$$", 1
    ; "a dollar inside an empty inline pair starts display math", "$$", 1, "$$$$", 2
    ; "typing the inline closer skips it", "$hello$", 6, "$hello$", 7
    ; "typing the first display closer skips it", "$$hello$$", 7, "$$hello$$", 8
    ; "typing the second display closer skips it", "$$hello$$", 8, "$$hello$$", 9
    ; "a dollar run in code does not close display math", "`$$hello$$`", 9, "`$$hello$$$$`", 10
    ]

let test_editor_wire_runs () =
  check "editor run wire preserves source spans, kinds and line pads"
    (Logseq_editor.parse_runs "0,4,p;4,6,d;6,18,a;18,29,r;29,29,z;" =
     [| (0, 4, "p"); (4, 6, "d"); (6, 18, "a"); (18, 29, "r"); (29, 29, "z") |]);
  check "empty editor run wire" (Logseq_editor.parse_runs "" = [||]);
  let entries = Array.init 1800 (fun i ->
    Printf.sprintf "%d,%d,p" (i * 12) (i * 12 + 12)) in
  let parsed = Logseq_editor.parse_runs (String.concat ";" (Array.to_list entries)) in
  check "long editor wire retains every source span"
    (Array.length parsed = 1800 && parsed.(1799) = (21588, 21600, "p"))

(* ---- Editor_cmds shared dispatch scenarios (web entry) ---- *)

(* the recording host stands in for the browser boundary; Editor_cmds,
   Editor_state, Outliner_ops and the fake worker stay real *)
let outcome_tag = function
  | Editor_cmds.Handled -> "handled"
  | Editor_cmds.Unavailable_command c -> "unavailable:" ^ c
  | Editor_cmds.Unimplemented c -> "unimplemented:" ^ c
  | Editor_cmds.Unknown c -> "unknown:" ^ c
  | Editor_cmds.No_target -> "no-target"

let rec cmds_after n f =
  ignore
    (Js.Promise.(resolve () |> then_ (fun () ->
         if n <= 0 then (f (); Js.Promise.resolve ())
         else (cmds_after (n - 1) f; Js.Promise.resolve ()))))

let test_editor_cmds () =
  let clip = ref [] and reveals = ref [] and dialogs = ref []
  and picked = ref 0 and plugs = ref [] and reports = ref [] in
  let invokes = ref [] in
  let prev_model = !Runtime.read_model in
  Editor_cmds.install_host
    { Editor_cmds.clipboard_write = (fun s -> clip := !clip @ [ s ])
    ; pick_files = (fun () -> incr picked)
    ; show_file_in_folder =
        Editor_cmds.Supported (fun uuid -> reveals := !reveals @ [ uuid ])
    ; exec_plugin_ctx =
        Editor_cmds.Supported
          (fun ~uuid ~plugin ~key ->
            plugs := !plugs @ [ (uuid, plugin, key) ])
    ; report_error =
        (fun label detail -> reports := !reports @ [ (label, detail) ])
    };
  (* delegate to the drive suite's handler — it logs apply-outliner-ops
     into sdk_ops_log, which is the ops channel below *)
  ignore
    (Fake_worker.install (fun name args ->
         invokes := !invokes @ [ name ];
         (match name with
          | "thread-api/get-property-closed-values" ->
              Wire.List
                [ Wire.Map
                    [ Wire.kw "logseq.property/value", Wire.String "Doing"
                    ; Wire.kw "db/id", Wire.Int 7 ] ]
          | "thread-api/get-case-page" ->
              Wire.Map [ Wire.kw "db/id", Wire.Int 7 ]
          | _ -> Test_drive.worker_handler name args)));
  (* detached model readers (Editor_state.find, apply_result's repo gate,
     refresh paths) see this model for the scenario's duration — the
     mounted app's own view model is untouched. Restored in drain. *)
  Runtime.read_model := (fun () ->
      { Model.initial with
        Model.repo = Some "logseq_db_test"
      ; Model.journals = [ page [ block "c1" "Copy me" ] ]
      });
  Web_dom.on_document_event "ls:open-dialog" (fun ev ->
      match
        Option.bind (Js.Json.decodeObject (Web_dom.js_get ev "detail"))
          (fun d ->
            Option.bind (Js.Dict.get d "name") Js.Json.decodeString)
      with
      | Some n -> dialogs := !dialogs @ [ n ]
      | None -> ());
  Shared_scenarios_editor_cmds.run
    { Shared_scenarios_editor_cmds.check = check
    ; run = (fun ~command ~block ~value ->
          outcome_tag (Editor_cmds.run ~scope:(Editor_state.interaction_scope ()) ~command ~block ~value ~occurrence_id:None ~occurrence_type:None))
    ; (* deferred worker-fed ops ride deeper promise chains (title parse,
         op resolve, apply) — give the drain enough microtask ticks, then
         restore the swapped model reader + worker and report *)
      drain = (fun f ->
          cmds_after 25 (fun () ->
              f ();
              Runtime.read_model := prev_model;
              ignore (Fake_worker.install Test_drive.worker_handler);
              Js.log
                (Printf.sprintf
                   "%d checks, %d failures, %d expected-failures, %d unexpected-passes"
                   !checks !failures !expected_failures !unexpected_passes);
              if !failures > 0 then exit 1))
    ; install = (fun () -> ())
    ; set_editing = (fun u ->
          (* silent — a request_flush re-render is pointless here and would
             run view code over the borrowed model reader *)
          Editor_state.set_silent (fun st ->
              { st with
                Editor_state.editing =
                  Option.map
                    (fun uuid ->
                      Editor_state.mk_editing ~uuid ~buffer:"Copy me"
                        ~scope:"main" ~base:"Copy me" ())
                    u }))
    ; clipboard = (fun () -> !clip)
    ; reveals = (fun () -> !reveals)
    ; dialogs = (fun () -> !dialogs)
    ; picked = (fun () -> !picked)
    ; plugin_calls = (fun () -> !plugs)
    ; reports = (fun () -> !reports)
    ; invokes = (fun () -> !invokes)
    ; (* every apply-outliner-ops lands in the drive handler's log —
         sync-stage ops as well as the deferred ones *)
      ops = (fun () ->
          List.filter_map
            (function
              | Wire.Array (Wire.Keyword n :: _) -> Some n
              | _ -> None)
            !Test_drive.sdk_ops_log)
    ; plugin_ctx_supported = true
    }

let test_merge_source () =
  List.iter (fun left ->
    let merged, caret = Editor_actions.merge_source left "suffix" in
    check ("merge token separator " ^ left)
      (merged = left ^ " suffix" && caret = String.length left + 1)
  ) [ "[[node]]"; "#tag"; "#[[tag name]]"; "https://example.test/path"
    ; "[label](https://example.test)"; "**[[node]]**" ];
  List.iter (fun (left, right, expected) ->
    check ("merge literal boundary " ^ left ^ right)
      (fst (Editor_actions.merge_source left right) = expected)
  ) [ "plain", "suffix", "plainsuffix"
    ; "[[node]] ", "suffix", "[[node]] suffix"
    ; "[[node]]", " suffix", "[[node]] suffix"
    ; "[[node]]", "", "[[node]]"
    ; "", "suffix", "suffix"
    ; "`#tag`", "suffix", "`#tag`suffix" ]

(* ---- Model.move_selected_top_blocks ---- *)

let test_move () =
  let p = page [ block "a" "1"; block "b" "2"; block "c" "3"; block "d" "4" ] in
  (* move [c,d] up swaps with the preceding block -> [1,3,4,2] *)
  let up = Model.move_selected_top_blocks p [ "c"; "d" ] true in
  eq "move pair up" [ "1"; "3"; "4"; "2" ] (titles up)
    (String.concat ",");
  (* moving up again reaches the top *)
  let top2 = Model.move_selected_top_blocks up [ "c"; "d" ] true in
  eq "move pair up twice" [ "3"; "4"; "1"; "2" ] (titles top2)
    (String.concat ",");
  (* third up at the top is a no-op *)
  let top3 = Model.move_selected_top_blocks top2 [ "c"; "d" ] true in
  eq "move at top is no-op" [ "3"; "4"; "1"; "2" ] (titles top3)
    (String.concat ",");
  (* move [a,b] down swaps with the following block -> [3,1,2,4] *)
  let down = Model.move_selected_top_blocks p [ "a"; "b" ] false in
  eq "move pair down" [ "3"; "1"; "2"; "4" ] (titles down)
    (String.concat ",");
  (* single element up *)
  let one = Model.move_selected_top_blocks p [ "b" ] true in
  eq "move single up" [ "2"; "1"; "3"; "4" ] (titles one)
    (String.concat ",");
  (* top block cannot move up *)
  let top = Model.move_selected_top_blocks p [ "a" ] true in
  eq "top cannot move up" [ "1"; "2"; "3"; "4" ] (titles top)
    (String.concat ",");
  (* bottom block cannot move down *)
  let bot = Model.move_selected_top_blocks p [ "d" ] false in
  eq "bottom cannot move down" [ "1"; "2"; "3"; "4" ] (titles bot)
    (String.concat ",");
  (* non-contiguous selection is left for the worker to reconcile *)
  let nc = Model.move_selected_top_blocks p [ "a"; "c" ] true in
  eq "non-contiguous no-op" [ "1"; "2"; "3"; "4" ] (titles nc)
    (String.concat ",");
  (* unknown uuid: selection resolves to nothing *)
  let none = Model.move_selected_top_blocks p [ "zzz" ] true in
  eq "unknown uuid no-op" [ "1"; "2"; "3"; "4" ] (titles none)
    (String.concat ",");
  (* dedup: same uuid twice behaves like once *)
  let dup = Model.move_selected_top_blocks p [ "b"; "b" ] true in
  eq "dup selection deduped" [ "2"; "1"; "3"; "4" ] (titles dup)
    (String.concat ",");
  let first = block "a" "First" in
  let children = [first; block "b" "Second"; block "c" "Third"; block "d" "Fourth"] in
  let outline = [block ~children "value" "Description"] in
  let order label expected result =
    let parent = List.hd (Option.get result) in
    eq label expected (List.map (fun b -> b.Model.block_title) parent.Model.block_children)
      (String.concat ",")
  in
  let move ids placement = Model.reorder_in_blocks outline ids placement in
  order "nested pair up" ["First"; "Third"; "Fourth"; "Second"] (move ["c"; "d"] `Up);
  order "nested pair down" ["First"; "Fourth"; "Second"; "Third"] (move ["b"; "c"] `Down);
  order "drop at top" ["Fourth"; "First"; "Second"; "Third"] (move ["d"] (`Before "a"));
  order "drop after sibling" ["First"; "Third"; "Second"; "Fourth"] (move ["b"] (`After "c"));
  check "skip partial sibling moves" (move ["value"; "b"] `Up = None);
  check "skip cross-parent drops" (move ["b"] (`After "value") = None);
  check "skip non-contiguous drops" (move ["a"; "c"] (`After "d") = None);
  let result = Model.delete_selected_in_blocks outline ["b"; "d"] in
  order "delete nested selection" ["First"; "Third"] result;
  check "preserve unrelated row identity"
    (List.hd (List.hd (Option.get result)).Model.block_children == first)

(* ---- Update.update ---- *)

let test_update () =
  let m0 = Model.initial in
  check "A failed startup leaves loading and displays its error"
    ((Update.update m0 (Action.Boot_failed "Graph configuration failed")).phase
      = Model.Failed "Graph configuration failed");
  let config=Wire.Map [Wire.kw "start-of-week",Wire.Int 0] in
  let m1 = Update.update m0 (Action.Boot_graph_ready ("logseq_db_x",config)) in
  check "Graph-ready publishes the loaded graph configuration" (m1.graph_config=config);
  let updated=Wire.Map [Wire.kw "start-of-week",Wire.Int 5] in
  let m2=Update.update m1 (Action.Graph_config_loaded ("logseq_db_x",updated)) in
  check "Saving config updates the current graph snapshot" (m2.graph_config=updated);
  let stale=Update.update m2 (Action.Graph_config_loaded ("logseq_db_old",config)) in
  check "Late config writes cannot replace the new graph's preferences" (stale.graph_config=updated);
  check "Closing a graph releases its configuration"
    ((Update.update stale Action.Graph_closed).graph_config=Wire.Map []);
  check "boot_ready -> Ready"
    (m1.phase = Model.Ready && m1.repo = Some "logseq_db_x");
  let m2 = Update.update m1 (Action.Navigate_to (Model.Page "foo")) in
  (match (m2.route, m2.route_page) with
   | Model.Page "foo", None -> check "navigate clears route_page" true
   | _ -> check "navigate clears route_page" false);
  (* toast ids are allocated sequentially *)
  let toast = { Model.toast_id = 0; toast_text = "hi"; toast_kind = "success"; toast_key = None; toast_code = None; toast_duration = None } in
  let m3 = Update.update m2 (Action.Toast_push toast) in
  let m3 = Update.update m3 (Action.Toast_push toast) in
  eqi "two toasts" 2 (List.length m3.toasts);
  (* newest first; ids still allocated sequentially *)
  check "toast ids sequential"
    (List.map (fun (t : Model.toast) -> t.toast_id) m3.toasts = [ 1; 0 ]);
  let m4 = Update.update m3 (Action.Toast_dismiss 0) in
  check "toast dismiss keeps second"
    (List.length m4.toasts = 1
    && (List.hd m4.toasts).Model.toast_id = 1);
  let m5 = Update.update m4 Action.Dismiss_all in
  check "dismiss clears menus" (m5.page_menu = None);
  (* sidebar toggles *)
  let m6 = Update.update m5 Action.Toggle_left_sidebar in
  check "left toggle" (m6.left_sidebar_open = not m5.left_sidebar_open);
  let m7 = Update.update m6 Action.Toggle_left_sidebar in
  check "left toggle back"
    (m7.left_sidebar_open = m5.left_sidebar_open)

(* ---- Decode.block_of_wire ---- *)

let test_decode () =
  let w =
    Wire.Map
      [ (Wire.kw "block/uuid", Wire.String "u1")
      ; (Wire.kw "block/title", Wire.String "hello")
      ; (Wire.kw "db/id", Wire.Int 7)
      ; (Wire.kw "block/level", Wire.Int 2)
      ; ( Wire.kw "block/children"
        , Wire.Array
            [ Wire.Map
                [ (Wire.kw "block/uuid", Wire.String "u2")
                ; (Wire.kw "block/title", Wire.String "child")
                ]
            ] )
      ]
  in
  let b = Decode.block_of_wire w in
  eqs "block title" "hello" b.Model.block_title;
  eqi "block level" 2 b.block_level;
  check "block uuid" (b.block_uuid = Some "u1");
  check "one child" (List.length b.block_children = 1);
  eqs "child title" "child" (List.hd b.block_children).block_title;
  (* block/name fallback when block/title missing *)
  let w2 = Wire.Map [ (Wire.kw "block/name", Wire.String "nm") ] in
  eqs "name fallback" "nm" (Decode.block_of_wire w2).block_title;
  (* Linked-reference rows use the same embed projection as page
     outlines. Static rows must project nested embed descendants too;
     otherwise the empty synthetic link row renders as a blank bullet. *)
  let nested_target =
    Decode.block_of_wire
      (Wire.Map
         [ (Wire.kw "block/uuid", Wire.String "nested-target")
         ; (Wire.kw "block/title", Wire.String "Nested target") ])
  in
  let nested_host =
    { (Decode.block_of_wire
         (Wire.Map
            [ (Wire.kw "block/uuid", Wire.String "nested-host")
            ; (Wire.kw "block/title", Wire.String "")
            ; ( Wire.kw "block/link"
              , Wire.Map [ (Wire.kw "db/id", Wire.Int 43) ]) ])) with
      Model.block_embed_children = [ nested_target ] }
  in
  let target =
    { (Decode.block_of_wire
         (Wire.Map
            [ (Wire.kw "block/uuid", Wire.String "target")
            ; (Wire.kw "block/title", Wire.String "Linked source") ])) with
      Model.block_children = [ nested_host ] }
  in
  let host =
    { (Decode.block_of_wire
         (Wire.Map
            [ (Wire.kw "block/uuid", Wire.String "host")
            ; (Wire.kw "block/title", Wire.String "")
            ; ( Wire.kw "block/link"
              , Wire.Map [ (Wire.kw "db/id", Wire.Int 42) ]) ])) with
      Model.block_embed_children = [ target ] }
  in
  check "wire embed retains its link id" (host.Model.block_link = Some 42);
  let rendered = Editor_state.rendered_block_tree ~scope:"linked-references" host in
  eqs "wire embed projects linked content" "Linked source" rendered.block_title;
  eqs "wire embed projects nested linked content" "Nested target"
    (List.hd rendered.block_children).block_title

(* ---- Wire helpers ---- *)

let test_wire () =
  let m =
    Wire.Map
      [ (Wire.kw "k1", Wire.String "v1"); (Wire.kw "k2", Wire.Int 42) ]
  in
  check "map_get_string hit"
    (Wire.map_get_string m "k1" = Some "v1");
  check "map_get_string miss"
    (Wire.map_get_string m "nope" = None);
  check "map_get_int hit" (Wire.map_get_int m "k2" = Some 42);
  check "map_get_uuid" (Wire.map_get_uuid m "k1" = Some "v1")

(* ---- Decode page/summary/toast ---- *)

let test_decode2 () =
  let p =
    Wire.Map
      [ (Wire.kw "block/title", Wire.String "My Page")
      ; (Wire.kw "block/uuid", Wire.Uuid "uuid-1")
      ; (Wire.kw "db/id", Wire.Int 9)
      ; (Wire.kw "block/journal-day", Wire.Int 20260927)
      ]
  in
  (match Decode.page_of_summary p with
   | Some page ->
       eqs "page title" "My Page" page.Model.page_title;
       check "page uuid" (page.page_uuid = Some "uuid-1");
       check "journal day" (page.page_journal_day = Some 20260927)
   | None -> check "page_of_summary" false);
  check "non-map -> None"
    (Decode.page_of_summary (Wire.String "x") = None);
  let icon id = Wire.Map [Wire.kw "type", Wire.String "emoji"; Wire.kw "id", Wire.String id] in
  let tag id title ident = Wire.Map [
    Wire.kw "db/id", Wire.Int id; Wire.kw "block/uuid", Wire.Uuid ("uuid-" ^ title);
    Wire.kw "title", Wire.String title; Wire.kw "ident", Wire.String ident;
    Wire.kw "icon", icon title] in
  let journal = Wire.Map [
    Wire.kw "block/title", Wire.String "Stored";
    Wire.kw "block/raw-title", Wire.String "Formatted";
    Wire.kw "block/journal-day", Wire.Int 20260927;
    Wire.kw "icon", icon "calendar";
    Wire.kw "tags", Wire.List [tag 9 "Journal" "logseq.class/Journal"; tag 1 "Page" "logseq.class/Page"]] in
  (match Router.journal_summaries (Wire.Array [journal]) with
   | [page] ->
       check "Journal summaries preserve the formatted title and current day"
         (page.page_title = "Formatted" && page.page_journal_day = Some 20260927);
       check "Journal chips retain their menu identities and exclude the implicit Page class"
         (page.page_tags = ["Journal"] && page.page_tag_idents = ["logseq.class/Journal"]
          && page.page_tag_db_ids = [9] && page.page_tag_uuids = ["uuid-Journal"]
          && page.page_internal && not page.page_recycled);
       check "Journal summaries carry both the explicit and ordered inherited icons"
         (page.page_icon = Some (Node_icon.emoji "calendar") &&
          page.page_tag_icons = List.map Node_icon.emoji ["Page"; "Journal"])
   | _ -> check "Journal summary decoded" false);
  (* repos: upload-temp filtered, non-Array -> [] *)
  let repos =
    Wire.Array
      [ Wire.Map [ (Wire.kw "name", Wire.String "logseq_db_a") ]
      ; Wire.Map [ (Wire.kw "name", Wire.String "upload-temp") ]
      ; Wire.Map [ (Wire.kw "name", Wire.String "Upload-Temp") ]
      ; Wire.Map [ (Wire.kw "name", Wire.String "logseq_db_b") ]
      ]
  in
  eq "repos filtered" [ "logseq_db_a"; "logseq_db_b" ]
    (Decode.repos_of_list_db repos)
    (String.concat ",");
  (* toast: [message kind ...] *)
  let t =
    Wire.Array [ Wire.String "Saved!"; Wire.Keyword "success" ]
  in
  (match Decode.toast_of_wire t with
   | Some toast ->
       eqs "toast text" "Saved!" toast.Model.toast_text;
       eqs "toast kind" "success" toast.toast_kind
   | None -> check "toast_of_wire" false);
  check "toast empty -> None"
    (Decode.toast_of_wire (Wire.Array []) = None);
  List.iter (fun (tail, expected) ->
    check "worker notification preserves lifetime"
      ((Option.get (Decode.toast_of_wire
          (Wire.Array ([Wire.String "validation"; Wire.Keyword "success"] @ tail)))).Model.toast_duration = expected))
    [[], Some 1500; [Wire.Bool true], Some 2000; [Wire.Bool false], Some 0;
     [Wire.Bool true; Wire.Nil; Wire.Int 4200], Some 4200]

(* ---- Router.parse_path ---- *)

let test_router () =
  let open Model in
  check "route empty" (Router.parse_path "" = Home);
  check "route slash" (Router.parse_path "/" = Home);
  check "route page"
    (Router.parse_path "page/foo" = Page "foo");
  check "route page decode"
    (Router.parse_path "page/my%20page" = Page "my page");
  check "route page nested name"
    (Router.parse_path "page/ns%2Fchild" = Page "ns/child");
  (* A block uuid inside the page segment resolves to the zoom view at load
     time, while /block/* itself is an unknown route. *)
  check "route page block deep link"
    (Router.parse_path "page/foo/block/header%202"
     = Page_block ("foo", "header 2"));
  check "route block is Not_found"
    (match Router.parse_path "block/abc-123" with
     | Not_found _ -> true
     | _ -> false);
  check "route journals"
    (Router.parse_path "all-journals" = Journals);
  check "route all-pages"
    (Router.parse_path "all-pages" = All_pages);
  check "route graphs" (Router.parse_path "graphs" = All_graphs);
  check "route import" (Router.parse_path "import" = Import);
  check "route settings"
    (Router.parse_path "settings" = Settings);
  (* hash paths that must NOT silently 404 — regression guards for the
     cmdk go/* items that navigate via these exact strings *)
  (* cljs parity: #/journals is the canonical master route *)
  check "#/journals is Journals"
    (Router.parse_path "journals" = Journals);
  check "#/all-graphs is Not_found"
    (match Router.parse_path "all-graphs" with
     | Not_found _ -> true
     | _ -> false);
  check "bare page is Not_found"
    (match Router.parse_path "page" with
     | Not_found _ -> true
     | _ -> false);
  check "unknown is Not_found"
    (match Router.parse_path "wat/ever" with
     | Not_found _ -> true
     | _ -> false)

(* ---- Fuzzy.fuzzy_search ---- *)

let test_fuzzy () =
  let data = [ "alpha"; "beta"; "alpine"; "gamma"; "alp" ] in
  let hits = Fuzzy.fuzzy_search ~extract:Fun.id ~limit:99 data "alp" in
  eq "fuzzy hits" [ "alp"; "alpha"; "alpine" ] hits
    (String.concat ",");
  (* subsequence, not substring: 'alpn' still matches "alpine" *)
  check "fuzzy subsequence"
    (List.mem "alpine" (Fuzzy.fuzzy_search ~extract:Fun.id ~limit:99 data "alpn"));
  (* no match -> dropped *)
  check "fuzzy non-match dropped"
    (Fuzzy.fuzzy_search ~extract:Fun.id ~limit:99 data "zzz" = []);
  (* limit truncates *)
  check "fuzzy limit"
    (List.length (Fuzzy.fuzzy_search ~extract:Fun.id ~limit:1 data "alp")
     = 1);
  (* clean-str strips spaces/brackets like cljs search *)
  check "fuzzy clean-str"
    (List.mem "page one"
       (Fuzzy.fuzzy_search ~extract:Fun.id ~limit:99
          [ "page one"; "other" ] "pageone"))

let test_edn () =
  let w =
    Wire.Map
      [ (Wire.kw "a", Wire.String "x")
      ; (Wire.kw "b", Wire.Int 5)
      ; (Wire.kw "c", Wire.Array [ Wire.Bool true; Wire.Nil ])
      ]
  in
  let s = Edn.to_string w in
  let back = Edn.parse s in
  check "edn roundtrip k1" (Wire.map_get_string back "a" = Some "x");
  check "edn roundtrip k2" (Wire.map_get_int back "b" = Some 5)

(* ---- Update.update: loaders, popups, no-ops ---- *)

let test_update_loaders () =
  let m0 = Model.initial in
  let m1 = Update.update m0 (Action.Repos_loaded [ "a"; "b" ]) in
  eq "repos loaded" [ "a"; "b" ] m1.Model.repos (String.concat ",");
  let p = page [ block "b1" "t" ] in
  let m2 = Update.update m1 (Action.Page_loaded p) in
  check "page_loaded sets route_page"
    (m2.route_page = Some p && not m2.page_missing);
  let reading = { m2 with phase = Ready; repo = Some "Books"; route = Model.Page "Reading list";
                          page_ref_count = 3; unlinked_exists = true } in
  let reopen repo = Update.update reading (Action.Boot_graph_ready (repo, Wire.Map [])) in
  let switching = reopen "Travels" in
  check "the incoming graph never shows the previous page or its reference views while loading"
    (switching.repo = Some "Travels" && switching.route <> reading.route
     && switching.route_page = None && not switching.page_missing
     && switching.page_ref_count = 0 && not switching.unlinked_exists);
  let same = reopen "Books" in
  check "reopening the same graph keeps its current page"
    (same.route = reading.route && same.route_page = Some p);
  let m3 = Update.update m2 Action.Page_load_failed in
  check "page_load_failed clears page + flags missing"
    (m3.route_page = None && m3.page_missing);
  let m4 = Update.update m3 (Action.Journals_loaded [ p ]) in
  check "journals loaded" (m4.journals = [ p ]);
  let m5 = Update.update m4 (Action.Ref_count_loaded 3) in
  check "ref count loaded" (m5.Model.page_ref_count = 3);
  let m6 = Update.update m5 (Action.Unlinked_exists true) in
  check "unlinked exists" m6.Model.unlinked_exists;
  let m6' = Update.update m6 Action.Unlinked_toggle_open in
  check "unlinked toggle" (m6'.Model.unlinked_open = not m6.Model.unlinked_open);
  (* identity arms return the model unchanged *)
  let ident a = Update.update m6 a == m6 in
  check "noop identity" (ident Action.Noop);
  check "refresh identity" (ident Action.Refresh_page);
  check "toggle_search identity" (ident Action.Toggle_search);
  check "worker_event identity"
    (ident (Action.Worker_event ("e", Wire.Nil)));
  check "block_content_changed identity"
    (ident (Action.Block_content_changed ("u", "t")))

let test_update_popups () =
  let m0 = Model.initial in
  let m1 = Update.update m0 Action.Title_edit_start in
  check "title edit start" m1.Model.editing_title;
  let m2 = Update.update m1 Action.Title_edit_done in
  check "title edit done" (not m2.editing_title);
  (* page_menu / appearance are mutually exclusive *)
  let m3 =
    Update.update m2 (Action.Page_menu_set (Some (10., 15., 20., true, None)))
  in
  check "page_menu set" (m3.page_menu = Some (10., 15., 20., true, None));
  let m4 = Update.update m3 (Action.Appearance_set true) in
  check "appearance clears page_menu"
    (m4.appearance && m4.page_menu = None);
  let m5 =
    Update.update m4 (Action.Page_menu_set (Some (3., 3., 4., false, None)))
  in
  check "page_menu clears appearance"
    (m5.page_menu = Some (3., 3., 4., false, None) && not m5.appearance);
  let m6 = Update.update m5 Action.Dismiss_all in
  check "dismiss_all clears page_menu" (m6.page_menu = None)

let test_update_popups2 () =
  let m7 = Update.update Model.initial Action.Dismiss_all in
  (* unlinked refs fold; unlinked_open defaults to true *)
  let m8 = Update.update m7 Action.Unlinked_toggle_open in
  check "unlinked open toggles off" (not m8.unlinked_open);
  check "unlinked open toggles back"
    (Update.update m8 Action.Unlinked_toggle_open).unlinked_open;
  let m12 = Update.update m8 Action.Toasts_clear in
  check "toasts cleared" (m12.toasts = []);
  (* Navigate_to resets all page-local UI state *)
  let dirty =
    { Model.initial with
      Model.editing_title = true
    ; page_menu = Some (0., 0., 0., true, None)
    ; appearance = true
    ; unlinked_open = true
    ; unlinked_exists = true
    ; page_ref_count = 5
    ; page_missing = true
    }
  in
  let nav = Update.update dirty (Action.Navigate_to Model.All_pages) in
  check "navigate resets page-local state"
    (nav.route = Model.All_pages && not nav.editing_title
    && nav.page_menu = None && not nav.appearance
    && not nav.unlinked_open && not nav.unlinked_exists
    && nav.page_ref_count = 0 && not nav.page_missing)

(* ---- Dates ---- *)

let in_every_zone : (string -> unit) -> unit = [%mel.raw {|
  function (test) {
    const previous = process.env.TZ;
    try {
      for (const zone of Intl.supportedValuesOf("timeZone")) {
        process.env.TZ = zone;
        test(zone);
      }
    } finally {
      if (previous === undefined) delete process.env.TZ;
      else process.env.TZ = previous;
    }
  }
|}]

let test_dates () =
  in_every_zone (fun zone ->
    let april = Dates.make ~year:2026 ~month:4 ~day:5 () in
    let september = Dates.make ~year:2026 ~month:9 ~day:28 () in
    check ("Local journal dates and calendar weeks in " ^ zone)
      (Dates.journal_day_of april = 20260405
       && Dates.journal_title_of april = "Apr 5th, 2026"
       && Dates.shift_day september 7 = Dates.make ~year:2026 ~month:10 ~day:5 ()));
  eqs "ordinal 1" "st" (Dates.ordinal_suffix 1);
  eqs "ordinal 2" "nd" (Dates.ordinal_suffix 2);
  eqs "ordinal 3" "rd" (Dates.ordinal_suffix 3);
  eqs "ordinal 4" "th" (Dates.ordinal_suffix 4);
  eqs "ordinal 11" "th" (Dates.ordinal_suffix 11);
  eqs "ordinal 13" "th" (Dates.ordinal_suffix 13);
  eqs "ordinal 21" "st" (Dates.ordinal_suffix 21);
  eqs "ordinal 22" "nd" (Dates.ordinal_suffix 22);
  eqs "ordinal 23" "rd" (Dates.ordinal_suffix 23);
  eqs "ordinal 31" "st" (Dates.ordinal_suffix 31);
  let d = Dates.make ~year:2026 ~month:9 ~day:27 ~hours:12 () in
  eqs "journal title" "Sep 27th, 2026" (Dates.journal_title_of d);
  eqi "journal day" 20260927 (Dates.journal_day_of d);
  eqi "add_days +1" 20260928
    (Dates.journal_day_of (Dates.add_days d 1));
  eqi "add_days month rollover" 20261001
    (Dates.journal_day_of (Dates.add_days d 4));
  eqi "add_days negative" 20260831
    (Dates.journal_day_of (Dates.add_days d (-27)));
  eqs "short date" "Sep 27, 2026"
    (Dates.short_date_of_ts 1790510400000.)

(* ---- Edn edge cases ---- *)

let test_edn2 () =
  let w = Edn.parse "{:a 1, ; trailing comment\n :b [2, 3]}" in
  check "comments + commas skipped"
    (Wire.map_get_int w "a" = Some 1
    && Wire.get w "b" = Some (Wire.Array [ Wire.Int 2; Wire.Int 3 ]));
  let w2 = Edn.parse "{:a 1 #_ :dropped :b 2}" in
  check "discard removes next form"
    (Wire.get w2 "dropped" = None
    && Wire.map_get_int w2 "b" = Some 2);
  check "toplevel discard -> nil" (Edn.parse "#_ 42" = Wire.Nil);
  check "set parse"
    (Edn.parse "#{1 2}" = Wire.Set [ Wire.Int 1; Wire.Int 2 ]);
  check "list parse"
    (Edn.parse "(1 :a)" = Wire.List [ Wire.Int 1; Wire.Keyword "a" ]);
  check "symbol parse" (Edn.parse "foo" = Wire.Symbol "foo");
  check "nil parse" (Edn.parse "nil" = Wire.Nil);
  check "negative int" (Edn.parse "-7" = Wire.Int (-7));
  check "float" (Edn.parse "2.5" = Wire.Float 2.5);
  check "bool" (Edn.parse "false" = Wire.Bool false);
  check "tagged literal decodes UUID"
    (Edn.parse "[#uuid \"x\"]"
     = Wire.Array [ Wire.Uuid "x" ]);
  List.iter (fun value ->
    check "EDN backup type round trip" (Edn.parse (Edn.to_string value) = value))
    [ Wire.Map []; Wire.Uuid "audit-id"; Wire.Date_ms 99L;
      Wire.Tagged ("audit/value", Wire.Array []);
      Wire.Map [Wire.kw "block/uuid", Wire.Uuid "audit-id";
        Wire.kw "block/created-at", Wire.Date_ms 1795056453000L] ];
  List.iter (fun source ->
    check "EDN rejects invalid tagged values"
      (try ignore (Edn.parse source); false with Edn.Parse_error _ -> true))
    ["#uuid nil"; "#inst \"not a date\""];
  let regex = {|#"\s+\uD83D\uDE00x"|} in
  check "EDN preserves regex escapes across a query round trip"
    (Edn.to_string (Edn.parse_exact regex) = regex);
  check "browser backups isolate literal percent escapes"
    (Asset_store.asset_dir "logseq_db_A B" = "/A B/assets"
     && Asset_store.asset_dir "logseq_db_Field%2fNotes" = "/Field%2fNotes/assets"
     && Asset_store.asset_dir "logseq_db_Field%41" = "/Field%41/assets"
     && Asset_store.asset_dir "logseq_db_A%20B" = "/A%20B/assets-v2");
  check "EDN combines escaped surrogate pairs and keeps the next character"
    (Edn.parse_exact {|"\u4e2d\ud83d\ude00x"|} = Wire.String {js|中😀x|js});
  List.iter (fun source ->
    check "EDN rejects malformed escapes and unterminated strings"
      (try ignore (Edn.parse_exact source); false with Edn.Parse_error _ -> true))
    [{|"\ud83dx"|}; {|"\ude00"|}; {|"\u000z"|}; {|"text|}];
  (* string escapes, both directions *)
  let s = "a\"b\\c\nd\te" in
  check "string escapes decode"
    (Edn.parse "\"a\\\"b\\\\c\\nd\\te\"" = Wire.String s);
  eqs "string escapes print" "\"a\\\"b\\\\c\\nd\\te\""
    (Edn.to_string (Wire.String s));
  eqs "print uuid" "#uuid \"u-1\"" (Edn.to_string (Wire.Uuid "u-1"));
  eqs "print tagged" "#x 1"
    (Edn.to_string (Wire.Tagged ("x", Wire.Int 1)));
  eqs "print inst" "#inst \"1970-01-01T00:00:00.099Z\"" (Edn.to_string (Wire.Date_ms 99L));
  eqs "print set" "#{1 2}"
    (Edn.to_string (Wire.Set [ Wire.Int 1; Wire.Int 2 ]));
  eqs "print list" "(1 :a)"
    (Edn.to_string (Wire.List [ Wire.Int 1; Wire.kw "a" ]));
  eqs "print int64" "42" (Edn.to_string (Wire.Int64 42L));
  eqs "print float" "2.5" (Edn.to_string (Wire.Float 2.5));
  eqs "print whole float" "2.0" (Edn.to_string (Wire.Float 2.));
  check "printed nonfinite floats round-trip as floats"
    (List.for_all
       (fun f ->
         let printed = Edn.to_string (Wire.Float f) in
         match Edn.parse printed with
         | Wire.Float parsed -> Edn.to_string (Wire.Float parsed) = printed
         | _ -> false)
       [ Float.infinity; -.Float.infinity; Float.nan ]);
  check "EDN rejects odd map"
    (try ignore (Edn.parse "{:a 1 :dangling}"); false with Edn.Parse_error _ -> true);
  check "exact EDN accepts trailing discard"
    (Wire.map_get_int (Edn.parse_exact "{:a 1} #_ :old; disabled setting") "a" = Some 1);
  check "exact EDN rejects trailing forms"
    (try ignore (Edn.parse_exact "{:a 1} }"); false with Edn.Parse_error _ -> true);
  check "exact EDN accepts delimiter character literals"
    (match Edn.parse_exact "{:a \\;}", Edn.parse_exact "{:a \\]}" with
     | Wire.Map _, Wire.Map _ -> true
     | _ -> false)

(* ---- Fuzzy ---- *)

let test_fuzzy2 () =
  eqs "clean_str strips + lowers" "abcdefg"
    (Fuzzy.clean_str "A[b] c\\d/e_f(g)");
  check "len dist equal" (Fuzzy.str_len_distance "abc" "xyz" = 1.0);
  check "len dist empty" (Fuzzy.str_len_distance "" "" = 1.0);
  check "len dist half" (Fuzzy.str_len_distance "ab" "abcd" = 0.5);
  check "starts_with" (Str_util.starts_with "foobar" "foo");
  check "starts_with neg"
    (not (Str_util.starts_with "foo" "foobar"));
  check "index_of empty" (Str_util.index_of "abc" "" = Some 0);
  check "index_of mid" (Str_util.index_of "abc" "bc" = Some 1);
  check "index_of miss" (Str_util.index_of "abc" "bd" = None);
  check "index_of longer" (Str_util.index_of "ab" "abc" = None);
  check "score exact > substring"
    (Fuzzy.score "foo" "foobar" > Fuzzy.score "foo" "xfoox");
  check "score substring > subsequence"
    (Fuzzy.score "foo" "xfoox" > Fuzzy.score "foo" "f0o0o");
  check "score non-subsequence = 0" (Fuzzy.score "q" "abc" = 0.0);
  (* multi-extract: max over fns, score>0 kept, sorted desc, limit *)
  let data =
    [ ("a", "alpha"); ("b", "beta"); ("c", "gamma"); ("d", "zed") ]
  in
  let got =
    Fuzzy.fuzzy_search_multi
      ~extract_fns:[ fst; snd ] ~limit:10 data "a"
  in
  eqi "multi-extract result count" 3 (List.length got);
  eqs "multi-extract best first" "a" (fst (List.hd got));
  let lim = Fuzzy.fuzzy_search ~extract:snd ~limit:2 data "a" in
  eqi "limit applied" 2 (List.length lim);
  check "empty extract skipped"
    (Fuzzy.fuzzy_search_multi
       ~extract_fns:[ (fun _ -> "") ] ~limit:5 data "a"
     = []);
  check "non-matching extract dropped"
    (Fuzzy.fuzzy_search ~extract:fst ~limit:5 data "zzz" = []);
  let group = "Time & date" in
  let time_commands =
    [ "Tomorrow", group; "Yesterday", group; "Today", group
    ; "Current time", group; "Date picker", group ]
  in
  eqs "multi-extract tie prefers the matching command name"
    "Current time"
    (fst
       (List.hd
          (Fuzzy.fuzzy_search_multi
             ~extract_fns:[ fst; snd ] ~limit:50 time_commands "time")))

(* ---- I18n + Commands_data ---- *)

let test_ui_strings () =
  eqs "t known key" "Create page" (I18n.t "cmdk.create/page");
  eqs "t unknown falls back to key" "no/such-key"
    (I18n.t "no/such-key");
  eqs "tf {1}" "Create page called 'X'"
    (I18n.tf "cmdk.info/create-page" [ "X" ]);
  eqs "tf extra arg unused" "Create page called 'X'"
    (I18n.tf "cmdk.info/create-page" [ "X"; "Y" ]);
  eqs "replace_all" "a-b-c"
    (I18n.replace_all "a+b+c" ~pat:"+" ~rep:"-");
  eqs "replace_all miss" "abc"
    (I18n.replace_all "abc" ~pat:"+" ~rep:"-");
  check "Translation replacement rejects empty patterns before allocating"
    (try ignore (I18n.replace_all "text" ~pat:"" ~rep:"x");false
     with Invalid_argument _ -> true);
  eqs "Translation replacement supports removing rich-text delimiters"
    {js|中文 café 😀|js}
    ({js|{{中文 café 😀}}|js}
     |> I18n.replace_all ~pat:"{{" ~rep:""
     |> I18n.replace_all ~pat:"}}" ~rep:"");
  check "built-in property ident→key"
    (I18n.built_in_ident_to_i18n_key "logseq.property/status"
     = Some "property.built-in/status");
  check "built-in closed-value ident→key"
    (I18n.built_in_ident_to_i18n_key "logseq.property/status.todo"
     = Some "property.status/todo");
  check "built-in nested property ident→key"
    (I18n.built_in_ident_to_i18n_key "logseq.property.code/lang"
     = Some "property.built-in/code-lang");
  check "built-in class ident→key"
    (I18n.built_in_ident_to_i18n_key "logseq.class/Task"
     = Some "class.built-in/task");
  check "built-in block ident→key strips ?"
    (I18n.built_in_ident_to_i18n_key "block/collapsed?"
     = Some "property.built-in/collapsed");
  check "user property ident→key is None"
    (I18n.built_in_ident_to_i18n_key "user.property/custom" = None);
  eqs "built-in display title uses dict" "Status"
    (I18n.built_in_display_title ~ident:"logseq.property/status" ~fallback:"RAW" ());
  eqs "built-in display title falls back when key missing" "RAW"
    (I18n.built_in_display_title ~ident:"logseq.property/no-such-thing" ~fallback:"RAW" ());
  (* this runner is macOS (navigator.platform = MacIntel): mod -> ⌘ *)
  eqs "decorate mod" (Platform.decode_utf8_bytes "\xe2\x8c\x98" ^ "+enter")
    (Commands_data.decorate_binding "mod+enter");
  eqs "display unbound" "" (Commands_data.display Commands_data.Unbound);
  eqs "display disabled" "Disabled"
    (Commands_data.display Commands_data.Disabled);
  eqs "display binds joined" "ctrl+a | ctrl+b"
    (Commands_data.display
       (Commands_data.Binds [ "ctrl+a"; "ctrl+b" ]))

(* ---- Block_parse ---- *)

let test_block_parse () =
  let uu = "01234567-89ab-cdef-0123-456789abcdef" in
  check "uuid_shaped" (Block_parse.uuid_shaped uu);
  check "uuid_shaped short" (not (Block_parse.uuid_shaped "abc"));
  check "uuid_shaped non-hex" (not (Block_parse.uuid_shaped
    "01234567-89ab-cdef-0123-456789abcdeg"));
  check "scan_tok page"
    (Block_parse.scan_tok "[[a]]" 0 = Some (`Page, "a", 5));
  check "scan_tok tag"
    (Block_parse.scan_tok "#tag" 0 = Some (`Tag, "tag", 4));
  check "scan_tok heading not a tag" (Block_parse.scan_tok "# h" 0 = None);
  check "scan_tok ## not a tag" (Block_parse.scan_tok "## x" 0 = None);
  check "scan_tok unclosed [[x" (Block_parse.scan_tok "[[x" 0 = None);
  (* plain title: no refs, title untouched *)
  let t', refs, tags, _ = Block_parse.parse_title "plain text" in
  check "plain title" (t' = "plain text" && refs = [] && tags = []);
  (* [[page]] -> [[uuid]] + ref map *)
  let t2, refs2, tags2, _ = Block_parse.parse_title "see [[Foo Bar]]" in
  (match refs2 with
   | [ m ] ->
       let u = Wire.map_get_uuid m "block/uuid" in
       check "page ref rewritten"
         (t2 = "see [[" ^ Option.value u ~default:"" ^ "]]"
         && Wire.map_get_string m "block/title" = Some "Foo Bar"
         && Wire.map_get_string m "block/name" = Some "foo bar"
         && Wire.map_get_string m "block/type" = Some "page"
         && tags2 = [])
   | _ -> check "page ref rewritten" false);
  (* #tag -> literal title + ref entry only (bare #x is a hash ref,
     never a block tag) *)
  let t3, refs3, tags3, _ = Block_parse.parse_title "x #Baz" in
  (match (refs3, tags3) with
   | [ r ], [] ->
       check "tag ref rewritten"
         (t3 = "x #Baz"
         && Wire.map_get_string r "block/title" = Some "Baz"
         && Wire.map_get_uuid r "block/uuid" <> None)
   | _ -> check "tag ref rewritten" false)

let test_block_parse2 () =
  let uu = "01234567-89ab-cdef-0123-456789abcdef" in
  (* already id-ref form: title kept, lookup ref emitted *)
  let t', refs, _, _ = Block_parse.parse_title ("see [[" ^ uu ^ "]]") in
  check "uuid ref passthrough"
    (t' = "see [[" ^ uu ^ "]]"
    && refs = [ Wire.Array [ Wire.kw "block/uuid"; Wire.Uuid uu ] ]);
  let literal = "((" ^ uu ^ "))" in
  check "parenthesized UUIDs are plain text"
    (Block_parse.parse_title literal = (literal, [], [], []));
  check "only bracketed UUIDs contribute references in mixed text"
    (Block_parse.parse_title (literal ^ " [[" ^ uu ^ "]]")
     = (literal ^ " [[" ^ uu ^ "]]", refs, [], []));
  check "follow link ignores double parentheses"
    (Editor_keys.link_at_caret literal 4 = None
     && Editor_keys.link_at_caret "((plain))" 4 = None);
  check "follow link still recognizes node references and URLs"
    (Editor_keys.link_at_caret ("[[" ^ uu ^ "]]") 4 = Some (`Page uu)
     && Editor_keys.link_at_caret "[site](https://example.org)" 2 = Some (`Url "https://example.org")
     && Editor_keys.link_at_caret "https://example.org" 4 = Some (`Url "https://example.org"));
  (* same page twice: one ref map, both occurrences share the uuid *)
  let t3, refs3, _, _ = Block_parse.parse_title "[[X]] and [[X]]" in
  (match refs3 with
   | [ m ] -> (
       match Wire.map_get_uuid m "block/uuid" with
       | Some u ->
           check "dedup shares uuid"
             (t3 = "[[" ^ u ^ "]] and [[" ^ u ^ "]]")
       | None -> check "dedup shares uuid" false)
   | _ -> check "dedup shares uuid" false);
  (* #[[name]] tag form *)
  let t4, refs4, tags4, _ = Block_parse.parse_title "#[[Two Words]]" in
  check "#[[x]] tag"
    (List.length refs4 = 1 && List.length tags4 = 1
    && String.sub t4 0 3 = "#[[");
  (* title_fields drops empty collections *)
  eqi "title_fields plain" 1
    (List.length (fst (Block_parse.title_fields "plain")));
  eqi "title_fields with refs" 2
    (List.length (fst (Block_parse.title_fields "a [[p]] #t")))

(* ---- Title_refs ---- *)

let test_title_refs () =
  let refs, tags, hash =
    Title_refs.scan_title "a [[X]] b #y c [[X]] #[[Z]] d #y"
  in
  (* dedup keeps the LAST occurrence: order is right-to-left *)
  eq "scan_title refs deduped" [ "y"; "Z"; "X" ] refs
    (String.concat ",");
  (* #[[Z]] and the bare #y both tag the block (cljs parity) *)
  eq "scan_title tags deduped" [ "y"; "Z" ] tags
    (String.concat ",");
  eq "scan_title hash deduped" [ "y" ] hash
    (String.concat ",");
  check "scan_title empty" (Title_refs.scan_title "plain" = ([], [], []));
  let link = "[#271](https://github.com/logseq/logseq_journal/pull/271)" in
  check "Markdown issue links have no tag metadata"
    (Title_refs.scan_title link = ([], [], []));
  check "an unfinished link inside a fence cannot hide later tags"
    (Title_refs.scan_title "```md\n[#271](https://example.org\n```\n#outside )"
     = (["outside"], ["outside"], ["outside"]));
  eqs "normalize ident" "HelloWorld!"
    (Title_refs.normalize_ident_name_part "Hello World!");
  eqs "normalize digit prefix" "NUM-3abc"
    (Title_refs.normalize_ident_name_part "3abc");
  eqs "normalize drops slash" "ab"
    (Title_refs.normalize_ident_name_part "a/b");
  eqs "replace_all" "aYbYc"
    (Title_refs.replace_all "aXbXc" ~pat:"X" ~rep:"Y");
  eqs "replace_all empty pat" "ab"
    (Title_refs.replace_all "ab" ~pat:"" ~rep:"Y");
  eqs "replace_all overlap" "Ya"
    (Title_refs.replace_all "aaa" ~pat:"aa" ~rep:"Y");
  let resolved =
    [ { Title_refs.name = "X"; uuid = "u1"; is_tag = false
      ; is_hash = false; fresh = true; entity = Wire.Nil }
    ; { Title_refs.name = "y"; uuid = "u2"; is_tag = true
      ; is_hash = true; fresh = true; entity = Wire.Nil }
    ; { Title_refs.name = "foobar"; uuid = "u3"; is_tag = true
      ; is_hash = true; fresh = true; entity = Wire.Nil } ]
  in
  eqs "only rewrite the tag outside the Markdown link"
    "[#y](https://example.org) #[[u2]]"
    (Title_refs.rewrite_title "[#y](https://example.org) #y" resolved);
  eqs "rewrite page + bare tag" "a [[u1]] #[[u2]]"
    (Title_refs.rewrite_title "a [[X]] #y" resolved);
  eqs "rewrite #[[name]]" "#[[u1]]"
    (Title_refs.rewrite_title "#[[X]]" resolved);
  check "tag_name_at boundary"
    (Title_refs.tag_name_at "#foobar x" 1 resolved
     = Some (List.nth resolved 2));
  check "tag_name_at no boundary"
    (Title_refs.tag_name_at "#yz!" 1
       [ { Title_refs.name = "y"; uuid = "u"; is_tag = true
         ; is_hash = true; fresh = true; entity = Wire.Nil } ]
     = None)

let test_title_refs2 () =
  let pm = Title_refs.new_page_map "Foo Bar" "u1" in
  check "new_page_map"
    (Wire.map_get_string pm "block/name" = Some "foo bar"
    && Wire.map_get_string pm "block/title" = Some "Foo Bar"
    && Wire.get pm "block/uuid" = Some (Wire.Uuid "u1")
    && Wire.get pm "block/tags"
       = Some (Wire.Array [ Wire.kw "logseq.class/Page" ]));
  let tm = Title_refs.new_tag_map "Baz" "u2" in
  (match Wire.get tm "db/ident" with
   | Some (Wire.Keyword i) ->
       check "new_tag_map ident" (Str_util.starts_with i "user.class/Baz-")
   | _ -> check "new_tag_map ident" false);
  check "new_tag_map tags + extends"
    (Wire.get tm "block/tags"
     = Some (Wire.Array [ Wire.kw "logseq.class/Tag" ])
    && Wire.get tm "logseq.property.class/extends"
       = Some (Wire.kw "logseq.class/Root"));
  check "uuid_lookup"
    (Title_refs.uuid_lookup "u"
     = Wire.Array [ Wire.kw "block/uuid"; Wire.Uuid "u" ]);
  let p =
    { Title_refs.title = "t"
    ; refs = [ Wire.String "r" ]
    ; tags = [ Wire.String "g" ] }
  in
  check "kvs_of_parsed"
    (Title_refs.kvs_of_parsed p
     = [ (Wire.String "block/refs", Wire.List [ Wire.String "r" ])
       ; (Wire.String "block/tags", Wire.List [ Wire.String "g" ]) ]);
  check "kvs_of_parsed empty"
    (Title_refs.kvs_of_parsed
       { Title_refs.title = "t"; refs = []; tags = [] }
     = [])

(* ---- Decode: labels, order lists, reactions, children ---- *)

let wmap kvs = Wire.Map (List.map (fun (k, v) -> (Wire.kw k, v)) kvs)

let () =
  let author = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" in
  let other = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb" in
  List.iter (fun (owner, current_user, expected) ->
    let wire = wmap (match owner with
      | None -> []
      | Some uuid -> ["logseq.property/created-by-ref",
          wmap ["block/uuid", Wire.Uuid uuid]]) in
    let comment = Decode.block_of_wire wire in
    check "comment edit/delete ownership matches the current user"
      (Comments_ops.comment_owned_by ~current_user comment = expected))
    [None, None, true; None, Some author, false;
     Some author, None, false; Some author, Some other, false;
     Some author, Some author, true]

let pdf_payload color =
  let rect =
    wmap
      [ ("x1", Wire.Float 1.); ("y1", Wire.Float 2.)
      ; ("x2", Wire.Float 3.); ("y2", Wire.Float 4.)
      ; ("width", Wire.Float 100.); ("height", Wire.Float 200.) ]
  in
  wmap
    [ ("page", Wire.Int 1)
    ; ( "position"
      , wmap
          [ ("bounding", rect); ("rects", Wire.Array [ rect ])
          ; ("page", Wire.Int 1) ] )
    ; ("content", wmap [ ("text", Wire.String "pdf text") ])
    ; ("properties", wmap [ ("color", Wire.kw color) ]) ]

let test_annotation_writes ~finish =
  let open Promise_ext in
  let uuid = "00000000-0000-4000-8000-000000000123" in
  let page = { (Test_check.page []) with Model.page_uuid = Some uuid } in
  let origin = { Model.initial with repo = Some "A"; route = Model.Block_zoom uuid;
                                    route_page = Some page } in
  let highlight = Option.get (Decode.hl_of_wire (Some (pdf_payload "blue"))) in
  let hl = { highlight with Model.hl_id = Some uuid } in
  let saved = !model_stub and worker = !Runtime.worker and send = !Runtime.app_send
  and hash = Ui_services.nav_hash () and gen = !Runtime.load_gen in
  let writes = ref [] and switch_on = ref "" and deleted = ref false in
  let start endpoint =
    writes := [];
    deleted := false;
    switch_on := endpoint;
    model_stub := origin;
    Ui_services.nav_set_hash ("#/page/" ^ uuid ^ "?graph-id=A")
  in
  Runtime.app_send := (fun action ->
      model_stub := Update.update !model_stub action;
      true);
  ignore (Fake_worker.install (fun name args ->
    if name = !switch_on then (
      model_stub := { origin with repo = Some "B" };
      Ui_services.nav_set_hash ("#/page/" ^ uuid ^ "?graph-id=B"));
    match name, args with
    | "thread-api/get-property-closed-values", _ ->
        Wire.Array [wmap ["block/title", Wire.String "blue"; "db/id", Wire.Int 42]]
    | "thread-api/entity", _ -> wmap ["logseq.property.pdf/hl-value", pdf_payload "yellow"]
    | "thread-api/apply-outliner-ops", [repo; ops; _] ->
        if ops = Wire.Array [Outliner_ops.delete_blocks [uuid]] then deleted := true;
        writes := (repo, ops) :: !writes;
        wmap []
    | "thread-api/get-blocks", _ when not !deleted ->
        Wire.Array [wmap ["block", wmap ["block/uuid", Wire.Uuid uuid]]]
    | _ -> Wire.Array []));
  let settle () = Js.Promise.make (fun ~resolve ~reject:_ ->
      ignore (Js.Global.setTimeout ~f:(fun () -> let value = () in resolve value [@u]) 0)) in
  ignore (
    start "thread-api/entity";
    Pdf_assets.update_hl_block hl;
    let* () = settle () in
    check "A recolor cannot write a copied annotation in another graph" (!writes = []);
    start "";
    Pdf_assets.update_hl_block hl;
    let* () = settle () in
    check "A recolor writes both colors together and preserves the highlight"
      (!writes = [Wire.String "A", Wire.Array
          [Outliner_ops.set_block_property uuid "logseq.property.pdf/hl-color" (Wire.Int 42);
           Outliner_ops.set_block_property uuid "logseq.property.pdf/hl-value" (pdf_payload "blue")]]);
    start "thread-api/apply-outliner-ops";
    Pdf_assets.del_ref_block hl;
    let* () = settle () in
    check "A late delete cannot clear the same annotation in another graph"
      ((!model_stub).repo = Some "B" && (!model_stub).route_page = Some page);
    start "";
    Outliner_ops.schedule_save "00000000-0000-4000-8000-000000000456" "pending";
    Pdf_assets.del_ref_block hl;
    model_stub := Update.update origin (Action.Page_loaded page);
    let* () = settle () in
    check "A delete cancelled while saving keeps the annotation visible"
      (not !deleted && (!model_stub).route_page = Some page);
    start "";
    Pdf_assets.del_ref_block hl;
    model_stub := Update.update origin (Action.Page_loaded page);
    let* () = settle () in
    check "A refresh after submission cannot keep a deleted annotation visible"
      (!deleted && (!model_stub).page_missing);
    start "thread-api/get-blocks";
    Pdf_assets.del_ref_block hl;
    let* () = settle () in
    check "A graph switch during the page refresh preserves the new graph"
      ((!model_stub).repo = Some "B" && (!model_stub).route_page = Some page);
    start "";
    Pdf_assets.del_ref_block hl;
    let* () = settle () in
    check "Deleting the visible annotation clears the page"
      ((!model_stub).page_missing && (!model_stub).route_page = None);
    model_stub := saved;
    Runtime.worker := worker;
    Runtime.app_send := send;
    Runtime.load_gen := gen;
    Ui_services.nav_set_hash hash;
    finish ();
    Js.Promise.resolve ())

let test_decode3 () =
  (* prop_label accepts scalar and entity-map values *)
  check "prop_label keyword"
    (Decode.prop_label (wmap [ ("k", Wire.kw "v") ]) "k" = Some "v");
  check "prop_label int"
    (Decode.prop_label (wmap [ ("k", Wire.Int 5) ]) "k" = Some "5");
  check "prop_label entity title"
    (Decode.prop_label
       (wmap [ ("k", wmap [ ("block/title", Wire.String "T") ]) ]) "k"
     = Some "T");
  check "prop_label entity ident tail"
    (Decode.prop_label
       (wmap [ ("k", wmap [ ("db/ident", Wire.kw "a/b/c") ]) ]) "k"
     = Some "c");
  check "prop_label entity value"
    (Decode.prop_label
       (wmap [ ("k", wmap [ ("logseq.property/value", Wire.String "s") ]) ])
       "k" = Some "s");
  check "prop_label miss"
    (Decode.prop_label (wmap []) "k" = None);
  let stored color =
    wmap ["id", Wire.String "original"; "properties",
          wmap ["color", Wire.String color; "custom", Wire.Bool true]]
  in
  check "A recolor preserves string colors and unrelated annotation fields"
    (Outliner_ops.pdf_highlight_color_ops ~uuid:"original" ~color:"blue" ~color_id:42
       (wmap ["logseq.property.pdf/hl-value", stored "yellow"])
     = Some [Outliner_ops.set_block_property "original" "logseq.property.pdf/hl-color" (Wire.Int 42);
             Outliner_ops.set_block_property "original" "logseq.property.pdf/hl-value" (stored "blue")]);
  let annotation color_prop =
    wmap
      [ ("logseq.property.pdf/hl-value", pdf_payload "yellow")
      ; ( "logseq.property.pdf/hl-color"
        , wmap [ ("block/title", Wire.String color_prop) ] ) ]
  in
  (match Decode.annotation_hl_of_wire (annotation "blue") with
   | Some hl ->
       check "PDF annotation graph color overrides stale payload color"
         (hl.Model.hl_color = Some "blue" && hl.hl_text = "pdf text")
   | None -> check "PDF annotation decoded" false);
  check "Decoded annotation blocks carry the authoritative PDF color"
    ((Decode.block_of_wire (annotation "blue")).block_hl
     |> Option.map (fun hl -> hl.Model.hl_color) = Some (Some "blue"));
  (match Decode.annotation_hl_of_wire
           (wmap [ ("logseq.property.pdf/hl-value", pdf_payload "yellow") ]) with
   | Some hl ->
       check "PDF annotation payload color remains the fallback"
         (hl.Model.hl_color = Some "yellow")
   | None -> check "PDF annotation fallback decoded" false);
  check "order_list lowercases"
    (Decode.order_list_type_of_wire
       (wmap [ ("logseq.property/order-list-type", Wire.kw "Number") ])
     = Some "number");
  (* reactions grouped + counted by emoji id *)
  let em e = wmap [ ("logseq.property.reaction/emoji-id", Wire.String e) ] in
  let rw =
    wmap [ ("block.temp/reactions", Wire.Array [ em "x"; em "y"; em "x" ]) ]
  in
  let rs = Decode.reactions_of_wire rw in
  check "reactions grouped"
    (List.length rs = 2 && List.assoc "x" rs = 2
    && List.assoc "y" rs = 1);
  check "count_refs collection"
    (Decode.count_refs (wmap [ ("r", Wire.List [ Wire.Int 1 ]) ]) "r" = 1);
  check "count_refs miss" (Decode.count_refs (wmap []) "r" = 0);
  (* children with property markers are filtered out *)
  let parent =
    wmap
      [ ("block/uuid", Wire.String "p")
      ; ( "block/children"
        , Wire.Array
            [ wmap [ ("block/uuid", Wire.String "ok") ]
            ; wmap
                [ ("block/uuid", Wire.String "skip1")
                ; ("logseq.property/created-from-property", Wire.Int 1) ]
            ; wmap
                [ ("block/uuid", Wire.String "skip2")
                ; ("block/closed-value-property", Wire.Int 1) ] ]) ]
  in
  let b = Decode.block_of_wire parent in
  check "children filtered"
    (List.length b.block_children = 1
    && (List.hd b.block_children).block_uuid = Some "ok")

let test_decode4 () =
  (* order_list indices: consecutive same-type siblings number 1..n *)
  let ol t = ("logseq.property/order-list-type", Wire.kw t) in
  let bws =
    Wire.Array
      [ wmap [ ol "number" ]
      ; wmap [ ol "number" ]
      ; wmap [ ol "bullet" ]
      ; wmap []
      ]
  in
  let bs = Decode.blocks_of_wire bws in
  eq "order indices" [ Some 1; Some 2; Some 1; None ]
    (List.map (fun (b : Model.block) -> b.block_order_index) bs)
    (fun xs ->
      String.concat ","
        (List.map (fun o -> Option.value ~default:"_" (Option.map string_of_int o)) xs));
  let typed_children = List.init 4 (fun _ -> wmap [ol "number"]) @
    [wmap [ol "number"; "block.temp/order-list-index", Wire.String "e"]] in
  let parent = Decode.block_of_wire (wmap [ol "number"; "block/children", Wire.Array typed_children]) in
  check "Nested list snapshots use the same marker format for every sibling"
    (List.map (fun b -> b.Model.block_order_marker) parent.block_children
     = List.map (fun label -> Some label) ["a"; "b"; "c"; "d"; "e"]);
  (* block/link {:db/id} stub *)
  let lb =
    Decode.block_of_wire
      (wmap [ ("block/link", wmap [ ("db/id", Wire.Int 42) ]) ])
  in
  check "link db id" (lb.block_link = Some 42);
  (* tags: ints, int64s and {:db/id} stubs all collect *)
  let tb =
    Decode.block_of_wire
      (wmap
         [ ( "block/tags"
           , Wire.Array
               [ Wire.Int 1; Wire.Int64 2L
               ; wmap [ ("db/id", Wire.Int 3) ]; Wire.kw "skip" ]) ])
  in
  eq "tag ids" [ 1; 2; 3 ] tb.block_tag_ids
    (fun xs -> String.concat "," (List.map string_of_int xs));
  check "block/name makes it a page"
    ((Decode.block_of_wire (wmap [ ("block/name", Wire.String "n") ]))
       .block_is_page);
  let heading value = Decode.block_of_wire (wmap [ "logseq.property/heading", value ]) in
  check "heading-level field takes precedence"
    (Model.heading_level (Decode.block_of_wire
       (wmap [ "block/heading-level", Wire.Int 4; "logseq.property/heading", Wire.Bool true ]))
     = Some 4);
  let fixed = heading (Wire.Int 3) in
  check "explicit heading is independent of nesting"
    (Model.heading_level { fixed with block_level = 4 } = Some 3);
  check "heading prop out of range"
    (Model.heading_level (heading (Wire.Int 9)) = None);
  let auto = heading (Wire.Bool true) in
  check "automatic heading follows the level assigned after decoding"
    (Model.heading_level auto = Some 2
     && Model.heading_level { auto with block_level = 3 } = Some 4
     && Model.heading_level { auto with block_level = 7 } = Some 6)

let test_decode5 () =
  (* asset fields *)
  let a =
    Decode.block_of_wire
      (wmap
         [ ("logseq.property.asset/type", Wire.String "image")
         ; ("logseq.property.asset/width", Wire.Int 100)
         ; ("logseq.property.asset/height", Wire.Int64 50L)
         ; ( "logseq.property.asset/resize-metadata"
           , wmap [ ("width", Wire.Int 33) ] )
         ; ("logseq.property.asset/align", Wire.kw "center") ])
  in
  check "asset fields"
    (a.block_asset_type = Some "image" && a.block_asset_width = Some 100
    && a.block_asset_height = Some 50 && a.block_asset_resize = Some 33
    && a.block_asset_align = Some "center");
  let file block = Editor_state.local_asset_file "u1" block in
  check "local assets use the stored extension for reveal" (file a = Some "u1.image");
  check "remote assets do not offer local reveal"
    (file {a with block_asset_url = Some "https://example.test/asset"} = None);
  check "ordinary blocks do not offer local reveal"
    (file {a with block_asset_type = None} = None);
  (* comment targets count *)
  let c =
    Decode.block_of_wire
      (wmap
         [ ( "logseq.property.comments/blocks"
           , Wire.Array [ wmap []; wmap [] ]) ])
  in
  eqi "comment targets" 2 c.block_comment_targets;
  (* page predicates off route-info maps *)
  check "tag? flag"
    (Decode.is_tag_page (wmap [ ("tag?", Wire.Bool true) ]));
  check "tag via ident"
    (Decode.is_tag_page
       (wmap [ ("tags", Wire.Array [ wmap [ ("ident", Wire.String "logseq.class/Tag") ] ]) ]));
  check "not tag"
    (not (Decode.is_tag_page (wmap [ ("tag?", Wire.Bool false) ])));
  check "has_ident"
    (Decode.has_ident_page
       (wmap [ ("tags", Wire.Array [ wmap [ ("ident", Wire.String "i/j") ] ]) ])
       "i/j");
  check "property page"
    (Decode.is_property_page
       (wmap
          [ ( "tags"
            , Wire.Array [ wmap [ ("ident", Wire.String "logseq.class/Property") ] ]) ]));
  eq "tag titles" [ "T1"; "T2" ]
    (Decode.page_tag_titles
       (wmap
          [ ( "tags"
            , Wire.Array
                [ wmap [ ("title", Wire.String "T1") ]
                ; wmap [ ("ident", Wire.String "x") ]
                ; wmap [ ("title", Wire.String "T2") ] ]) ]))
    (String.concat ",");
  let route = Option.get (Decode.page_of_route_info (wmap [
    "page-title", Wire.String "Route";
    "tags", Wire.Array [
      wmap ["ident", Wire.String "logseq.class/Page"; "title", Wire.String "Page";
            "db/id", Wire.Int 1; "block/uuid", Wire.Uuid "page-class";
            "icon", wmap ["type", Wire.kw "emoji"; "id", Wire.String "e1"]];
      wmap ["ident", Wire.String "user.class/Team"; "title", Wire.String "Team";
            "db/id", Wire.Int 2; "block/uuid", Wire.Uuid "team-class"]]])) in
  check "Route tags keep visible chip identities and implicit inherited icons"
    (route.page_tags = ["Team"] && route.page_tag_idents = ["user.class/Team"]
     && route.page_tag_db_ids = [2] && route.page_tag_uuids = ["team-class"]
     && route.page_tag_icons = [Node_icon.emoji "e1"]);
  check "icon"
    (Node_icon.decode
       (wmap [ ("type", Wire.kw "emoji"); ("id", Wire.String "e1") ])
     = Some (Node_icon.emoji "e1"))

let test_decode6 () =
  (* view_blocks: library drops non-page subtrees; otherwise page-typed
     blocks get block_default_collapsed *)
  let nonpage = { (block "n" "x") with Model.block_is_page = false } in
  let pageblk = { (block "pg" "y") with Model.block_is_page = true
                                      ; block_children = [ nonpage ] } in
  let lib = Decode.view_blocks ~library:true [ pageblk; nonpage ] in
  check "library keeps pages only"
    (List.length lib = 1
    && (List.hd lib).block_uuid = Some "pg"
    && (List.hd lib).block_children = []);
  check "library keeps unchanged rows and list identity across updates"
    (Decode.pages_only lib == lib
     && List.hd (Decode.pages_only (nonpage :: lib)) == List.hd lib);
  let plain = Decode.view_blocks ~library:false [ pageblk; nonpage ] in
  check "non-library marks page children collapsed"
    (List.length plain = 2
    && (List.hd plain).block_default_collapsed
    && not (List.nth plain 1).block_default_collapsed);
  (* page_of_summary extras: icon, library, internal, add-object *)
  let p =
    wmap
      [ ("page-title", Wire.String "Library")
      ; ("page-uuid", Wire.Uuid "u")
      ; ("page-id", Wire.Int 7)
      ; ("built-in?", Wire.Bool true)
      ; ("icon", wmap [ ("type", Wire.kw "emoji"); ("id", Wire.String "i") ])
      ; ("add-object?", Wire.Bool true)
      ; ("tags", Wire.Array [ wmap [ ("title", Wire.String "Tg") ] ]) ]
  in
  (match Decode.page_of_summary p with
   | Some pg ->
       check "summary route-info keys"
         (pg.Model.page_title = "Library"
         && pg.page_uuid = Some "u" && pg.page_db_id = Some 7
         && pg.page_is_library && pg.page_add_object
         && pg.page_icon = Some (Node_icon.emoji "i")
         && pg.page_tags = [ "Tg" ])
   | None -> check "summary route-info keys" false);
  (* toast: kind defaults, non-string message rejected *)
  check "toast non-string kind -> info"
    ((Option.get
        (Decode.toast_of_wire
           (Wire.Array [ Wire.String "m"; Wire.Int 1 ])))
       .Model.toast_kind = "info");
  check "toast single-element -> None"
    (Decode.toast_of_wire (Wire.Array [ Wire.String "m" ]) = None);
  check "toast non-string msg -> None"
    (Decode.toast_of_wire (Wire.Array [ Wire.Int 1; Wire.String "x" ])
     = None);
  (* cljs frontend.handler.worker prefers :i18n-key over a Nil message *)
  check "toast i18n-key resolves via translate"
    ((Option.get
        (Decode.toast_of_wire
           ~translate:(fun key args ->
             key ^ ":" ^ String.concat "," args)
           (Wire.Array
              [ Wire.Nil
              ; Wire.Keyword "error"
              ; Wire.Nil
              ; Wire.Nil
              ; Wire.Nil
              ; Wire.Map
                  [ ( Wire.Keyword "i18n-key"
                    , Wire.Keyword "export/error-unexpected" )
                  ; ( Wire.Keyword "i18n-args"
                    , Wire.Array [ Wire.String "a"; Wire.String "b" ] )
                  ] ])))
       .Model.toast_text
     = "export/error-unexpected:a,b");
  check "toast i18n-key wins over literal message"
    ((Option.get
        (Decode.toast_of_wire
           ~translate:(fun key _ -> "translated:" ^ key)
           (Wire.Array
              [ Wire.String "literal"
              ; Wire.Keyword "success"
              ; Wire.Bool true
              ; Wire.Nil
              ; Wire.Int 1000
              ; Wire.Map
                  [ ( Wire.Keyword "i18n-key"
                    , Wire.Keyword "graph.validation/valid" ) ] ])))
       .Model.toast_text
     = "translated:graph.validation/valid")

(* ---- Editor_state pure helpers ---- *)

let test_editor_state () =
  let module P = Outliner_projection in
  let linked = {(block ~children:[block "embed-child" "child"] "linked" "Linked") with
    Model.block_ref_count = 1} in
  let linking = {(block "linking" "") with Model.block_link = Some 9;
    block_embed_children = [linked]} in
  let project ?previous ?repository ?reuse_roots blocks =
    P.create ?previous ?reuse_roots ~expanded:(fun ~scope:_ _ -> true)
      ~children_of:Editor_state.children_of
      [{P.section_key = "host"; repository; scope = "main";
        page = page blocks; is_last = true}] in
  let rows projection = List.filter_map (function P.Block row -> Some row | _ -> None)
      (P.rows projection) in
  let projected = rows (project [linking]) in
  check "Embed projection retains linked reference count"
    ((List.hd projected).P.block.Model.block_ref_count = 1);
  check "Embed projection replaces the linking row at the same depth"
    (List.map (fun (row : P.block_row) -> row.block.block_uuid, row.depth) projected
     = [Some "linked", 0; Some "embed-child", 1]);
  check "Embed projection preserves the host owner on the linked root only"
    (List.map (fun (row : P.block_row) -> row.block.block_original) projected
     = [Some ("linking", "main"); None]);
  let empty_page = {linked with Model.block_is_page = true; block_children = []} in
  check "Empty page embed retains its linked title row"
    (List.map (fun (row : P.block_row) -> row.block.block_title)
       (rows (project [{linking with block_embed_children = [empty_page]}])) = ["Linked"]);
  check "Loop-protected embed renders the original block"
    (List.map (fun (row : P.block_row) -> row.block.block_uuid)
       (rows (project [{linking with block_embed_children = []}])) = [Some "linking"]);
  check "Malformed embed projection fails fast"
    (try ignore (project [{linking with block_embed_children = [linked; linked]}]); false
     with Invalid_argument _ -> true);
  let first = block "stable-key" "Before" and sibling = block "unchanged-row" "" in
  let before = project [first; sibling] in
  let changed = {first with Model.block_title = "After"} in
  let after = project ~previous:before [changed; sibling] in
  let a = List.hd (rows before) and b = List.hd (rows after) in
  check "Editing a projected block preserves its key object"
    (a.P.row_key == b.P.row_key && b.P.block == changed);
  check "An unchanged sibling preserves its projected row"
    (List.nth (rows before) 1 == List.nth (rows after) 1);
  let other = project ~previous:after ~repository:"another-graph" [changed] in
  check "A repository change gives the same block UUID a separate projection key"
    ((List.hd (rows other)).P.row_key <> b.P.row_key);
  let inserted = block "new-row" "New" in
  let reordered = project ~previous:after [sibling; inserted; changed] in
  check "A mixed splice retains projected rows in the new order"
    (match rows reordered with
     | [first; middle; last] ->
         first == List.nth (rows after) 1 && middle.P.block == inserted && last == b
     | _ -> false);
  check "Reusing an occurrence still rejects a duplicate key"
    (try ignore (project ~previous:after [sibling; sibling]); false
     with Invalid_argument _ -> true);
  let linked_tail = [linking; sibling] in
  let base = project (first :: linked_tail) in
  let added = project ~previous:base ~reuse_roots:true (first :: inserted :: linked_tail) in
  let present = Option.get (P.key_for_uuid added ~scope:"main" ~uuid:"new-row") in
  check "Root insertion adds one row and keeps its linked suffix"
    (added.P.row_count = base.P.row_count + 1
     && added.embedded_sources == base.embedded_sources
     && List.tl (List.tl (rows added)) = List.tl (rows base)
     && not (P.contains base present));
  let removed = project ~previous:added ~reuse_roots:true (first :: linked_tail) in
  check "Root removal preserves the old snapshot's occurrence and navigation order"
    (removed.P.row_count = base.P.row_count
     && P.contains added present && not (P.contains removed present)
     && rows removed = rows base);
  let journal = List.init 600 (fun i -> block ("root-" ^ string_of_int i) "") in
  let check_move previous after =
    let next = project ~previous ~reuse_roots:true after in
    let expected = project after in
    check "Reparented journal rows match full projection, including ancestors and key lookups"
      (P.rows next = P.rows expected && List.for_all (fun row ->
         P.row_for_key next (P.key row) = Some row) (P.rows expected));
    next in
  let before_move = project journal in
  let indent = Option.get (Model.indent_blocks (page journal) ["root-593"]) in
  let indented = check_move before_move indent.Model.page_blocks in
  let outdent = Option.get (Model.outdent_blocks ~logical:false indent ["root-593"]) in
  let lifted = check_move indented outdent.Model.page_blocks in
  check "Local reparenting shares the journal index and preserves earlier snapshots"
    (indented.P.base_index == before_move.base_index && lifted.base_index == before_move.base_index
     && P.rows before_move = P.rows lifted && P.rows indented <> P.rows lifted);
  let across = Option.get (Model.indent_blocks (page journal) ["root-64"]) in
  ignore (check_move before_move across.Model.page_blocks);
  let initial = Option.get (P.key_for_uuid base ~scope:"main" ~uuid:"stable-key") in
  let removed_initial = project ~previous:base ~reuse_roots:true linked_tail in
  check "Deleting an indexed root clears it only in the new snapshot"
    (P.contains base initial && not (P.contains removed_initial initial)
     && P.find_block removed_initial ~scope:"main" ~uuid:"stable-key" = None);
  let added_blocks = List.init 70 (fun index ->
    block (Printf.sprintf "compact-index-%d" index) "") in
  let _, compacted = List.fold_left (fun (blocks, previous) inserted ->
    let blocks = inserted :: blocks in
    blocks, project ~previous ~reuse_roots:true blocks)
      (linked_tail, removed_initial) added_blocks in
  check "Compacting the splice index retains the projected rows"
    (compacted.P.row_count = removed_initial.P.row_count + List.length added_blocks
     && compacted.embedded_sources == removed_initial.embedded_sources);
  check "Compacting the splice index keeps earlier snapshots intact"
    (P.contains base initial && not (P.contains compacted initial));
  check "Compacting the splice index keeps new roots addressable"
    (List.for_all (fun (block : Model.block) ->
       let uuid = Option.get block.block_uuid in
       P.key_for_uuid compacted ~scope:"main" ~uuid <> None
       && P.key_for_uuid removed_initial ~scope:"main" ~uuid = None) added_blocks);
  check "Structural fallback preserves descendants when a whole root is removed"
    (let remaining = project ~previous:base ~reuse_roots:true [first; sibling] in
     remaining.P.embedded_sources = [] && List.length (rows remaining) = 2);
  let expanded = block ~children:(List.init 80 (fun i ->
      block (Printf.sprintf "chunk-child-%d" i) "")) "chunk-parent" "" in
  let tail = List.init 160 (fun i -> block (Printf.sprintf "chunk-sibling-%d" i) "") in
  let original = project (expanded :: tail) in
  let roots, spliced = List.fold_left (fun (roots, previous) i ->
    let roots = block (Printf.sprintf "chunk-insert-%d" i) "" :: roots in
    roots, project ~previous ~reuse_roots:true (expanded :: roots))
    (tail, original) (List.init 140 Fun.id) in
  let removed = project ~previous:spliced ~reuse_roots:true (expanded :: List.tl roots) in
  let chunk_index_matches projection =
    List.for_all (fun (section : P.projected_section) ->
      List.for_all (fun (chunk : P.body_chunk) ->
        Array.for_all (fun row ->
          match P.indexed_row projection (P.key row) with
          | Some entry -> entry.row == row && entry.chunk = Some chunk.id
          | None -> false) chunk.entries) section.body) projection.P.sections in
  check "Projected chunks preserve the key index across splits and deletion"
    (List.for_all chunk_index_matches [original; spliced; removed]
     && spliced.row_count = original.row_count + 140
     && removed.row_count = spliced.row_count - 1
     && P.key_for_uuid spliced ~scope:"main" ~uuid:"chunk-insert-139" <> None
     && P.key_for_uuid removed ~scope:"main" ~uuid:"chunk-insert-139" = None);
  check "A root splice across expanded descendants matches the full projection"
    (rows removed = rows (project (expanded :: List.tl roots))
     && List.hd (rows removed) == List.hd (rows original));
  let grandchild = block "g" "gc" in
  let child = block ~children:[ grandchild ] "c" "child" in
  let embed =
    { (block "e" "embed") with
      Model.block_link = Some 9
    ; block_embed_children = [ block "ee" "emb" ] }
  in
  let top = block "t" "top" in
  let blocks = [ child; embed; top ] in
  (* a :block/link row renders embed children in place of its own *)
  eqi "children_of link" 1
    (List.length (Editor_state.children_of embed));
  eqi "children_of normal" 1
    (List.length (Editor_state.children_of child));
  check "find_in nested"
    ((Option.map (fun (b : Model.block) -> b.block_uuid)
        (Editor_state.find_in blocks "g"))
     = Some (Some "g"));
  check "find_in descends into embed children"
    (Option.is_some (Editor_state.find_in blocks "ee"));
  check "find_in miss" (Editor_state.find_in blocks "zz" = None);
  (match Editor_state.find_parent_in blocks "g" with
   | Some (Some par, i) ->
       check "find_parent_in" (par.block_uuid = Some "c" && i = 0)
   | _ -> check "find_parent_in" false);
  check "find_parent_in misses top-level uuid"
    (Editor_state.find_parent_in blocks "t" = None);
  (* unmounted state falls back to initial *)
  check "editing none unmounted" (Editor_state.editing () = None);
  check "selection empty unmounted"
    (not (Editor_state.selection_active ()))

let test_editor_state_rt () =
  let saved_model = !model_stub in
  let gc = block "g" "gc" in
  let coll =
    { (block ~children:[ gc ] "c" "child") with
      Model.block_default_collapsed = true }
  in
  let t1 = block "t1" "a" and t2 = block "t2" "b" in
  set_page (Some (page [ coll; t1; t2 ]));
  eqi "flat_all includes collapsed subtree" 4
    (List.length (Editor_state.flat_all ()));
  let vis = Editor_state.flat_visible () in
  check "flat_visible skips collapsed subtree"
    (List.map
       (fun (b : Model.block) -> Option.value b.block_uuid ~default:"")
       vis
     = [ "c"; "t1"; "t2" ]);
  check "find via route_page" (Option.is_some (Editor_state.find "g"));
  (match Editor_state.find_parent "t1" with
   | Some (None, i) -> check "top-level parent idx" (i = 1)
   | _ -> check "top-level parent idx" false);
  (match Editor_state.find_parent "g" with
   | Some (Some par, i) ->
       check "nested parent" (par.block_uuid = Some "c" && i = 0)
   | _ -> check "nested parent" false);
  check "next_visible"
    (match Editor_state.next_visible "c" with
     | Some b -> b.block_uuid = Some "t1"
     | None -> false);
  check "prev_visible"
    (match Editor_state.prev_visible "t2" with
     | Some b -> b.block_uuid = Some "t1"
     | None -> false);
  check "prev_visible first" (Editor_state.prev_visible "c" = None);
  check "prev_sibling"
    (match Editor_state.prev_sibling "t2" with
     | Some b -> b.block_uuid = Some "t1"
     | None -> false);
  check "prev_sibling of first" (Editor_state.prev_sibling "c" = None);
  check "effective_collapsed flag"
    (Editor_state.effective_collapsed coll);
  check "effective_collapsed default false"
    (not (Editor_state.effective_collapsed t1));
  (* journals fallback when no page is loaded *)
  set_page None;
  set_journals [ page [ block "j" "j" ] ];
  eqi "page_blocks journals fallback" 1
    (List.length (Editor_state.page_blocks ()));
  let parent = block ~children:[t1; gc] "journal-parent" "" in
  let linked = {gc with Model.block_original = Some ("original", "embed")} in
  set_journals [page [parent; linked]; page []; page [t1; t2]];
  check "Journal parent lookup prefers a root in another journal to a nested occurrence"
    (Editor_state.find_parent_in_scope ~scope:"main" "t1" = Some (None, 2));
  check "Journal sibling bounds include the adjacent journal's roots"
    (Editor_state.has_siblings_on_both_sides ~scope:"main" "t1"
     && not (Editor_state.has_siblings_on_both_sides ~scope:"main" "t2"));
  check "Journal owner lookup preserves the first depth-first occurrence"
    (Editor_state.original_owner_in_scope ~scope:"main" "g" = ("g", "main"));
  set_journals [page [t1; coll]; page []; page [t2]];
  check "Visible neighbors cross empty journals without entering collapsed blocks"
    (Editor_state.next_visible "c" = Some t2
     && Editor_state.prev_visible "t2" = Some coll
     && Editor_state.prev_visible "t1" = None
     && Editor_state.next_visible "t2" = None);
  model_stub := saved_model

(* ---- Outliner_ops pure op builders ---- *)

let op_name_args o =
  match o with
  | Wire.Array [ Wire.Keyword n; Wire.Array args ] -> Some (n, args)
  | _ -> None

let test_outliner_ops () =
  eqs "sanity lc + slashes" "foo/bar"
    (Outliner_ops.page_name_sanity_lc " /Foo/Bar/ ");
  eqs "sanity all slashes" "" (Outliner_ops.page_name_sanity_lc "///");
  eqi "heading level" 2
    (Option.value
       (Outliner_ops.markdown_heading_level "## hi") ~default:0);
  check "heading needs space after #"
    (Outliner_ops.markdown_heading_level "#nospace" = None);
  check "heading >6 rejected"
    (Outliner_ops.markdown_heading_level "####### x" = None);
  check "heading absent"
    (Outliner_ops.markdown_heading_level "plain" = None);
  eqs "strip heading" "hi" (Outliner_ops.strip_markdown_heading "## hi" 2);
  check "op shape"
    (op_name_args (Outliner_ops.op "x-op" [ Wire.Int 1 ])
     = Some ("x-op", [ Wire.Int 1 ]));
  check "uuids_list"
    (Outliner_ops.uuids_list [ "a"; "b" ]
     = Wire.List [ Wire.Uuid "a"; Wire.Uuid "b" ]);
  check "op_opts"
    (Wire.get (Outliner_ops.op_opts "n") "outliner-op"
     = Some (Wire.Keyword "n"));
  (* block_map: title fields parsed, page/link flags *)
  let bm = Outliner_ops.block_map ~title:"See [[Pg]]" "u" in
  check "block_map uuid + parsed refs"
    (Wire.get bm "block/uuid" = Some (Wire.Uuid "u")
    && (match Wire.get bm "block/refs" with
        | Some (Wire.List [ _ ]) -> true | _ -> false));
  let bp = Outliner_ops.block_map ~title:"Page T" ~page:true "u" in
  check "block_map page"
    (Wire.map_get_string bp "block/name" = Some "page t"
    && Wire.get bp "block/tags"
       = Some (Wire.Set [ Wire.kw "logseq.class/Page" ]));
  check "block_map link"
    (Wire.get (Outliner_ops.block_map ~link:7 "u") "block/link"
     = Some (Wire.Int 7));
  check "block_map plain"
    (Outliner_ops.block_map "u"
     = Wire.Map [ (Wire.String "block/uuid", Wire.Uuid "u") ])

let test_outliner_ops2 () =
  (* normalized_title: markdown heading split out unless the block has a
     display type (the saved map itself is built async via
     block_map_parsed — Title_refs resolves entities through the worker) *)
  let saved_model = !model_stub in
  set_page None;
  eqs "normalized_title strips heading without trimming" "  hello [[P]]"
    (Outliner_ops.normalized_title "u" "  ## hello [[P]]");
  let codeblk =
    { (block "cb" "x") with Model.block_display_type = Some "code" } in
  set_page (Some (page [ codeblk ]));
  eqs "normalized_title code preserves source" " ## raw"
    (Outliner_ops.normalized_title "cb" " ## raw");
  model_stub := saved_model;
  check "delete_blocks op"
    (match op_name_args (Outliner_ops.delete_blocks [ "a" ]) with
     | Some ("delete-blocks", [ Wire.List [ Wire.Uuid "a" ]; Wire.Map [] ]) ->
         true
     | _ -> false);
  check "insert_blocks sibling flag"
    (match
       op_name_args
         (Outliner_ops.insert_blocks [ Wire.Int 1 ] "tgt" ~sibling:true)
     with
     | Some ("insert-blocks", [ _; Wire.Uuid "tgt"; Wire.Map _ as m ]) ->
         Wire.get m "sibling?" = Some (Wire.Bool true)
     | _ -> false);
  check "insert_blocks replace-empty opt-in"
    (match
       op_name_args
         (Outliner_ops.insert_blocks ~replace_empty_target:true []
            "tgt" ~sibling:false)
     with
     | Some ("insert-blocks", [ _; _; Wire.Map _ as m ]) ->
         Wire.get m "replace-empty-target?" = Some (Wire.Bool true)
     | _ -> false)

let test_outliner_ops3 () =
  let parent = "81ddcc75-063a-4faa-8385-4052a285eadd" in
  let child = "ca417953-3027-4d1f-b563-3aadc9b771e1" in
  let parent_ref = Wire.Array [Wire.kw "block/uuid"; Wire.Uuid parent] in
  let block uuid title attrs =
    Wire.Map ([Wire.kw "block/uuid", Wire.Uuid uuid;
               Wire.kw "block/title", Wire.String title] @ attrs) in
  let parent_block = block parent "Parent" [Wire.kw "user.property/priority", Wire.Int 3] in
  let child_block = block child "Child"
      [Wire.kw "block/parent", Wire.Map
        [Wire.kw "db/id", Wire.Int 4; Wire.kw "block/uuid", Wire.Uuid parent]] in
  let data = Editor_actions.encode_block_clipboard ~repo:"graph" ~cut:true
      [parent_block; child_block] in
  let cut, maps = match Editor_actions.decode_block_clipboard ~repo:"graph" data with
    | Some (Editor_actions.Clipboard_blocks (cut, maps)) -> cut, maps
    | _ -> failwith "Missing copied blocks" in
  let embed = Editor_actions.encode_embed_clipboard ~repo:"graph" parent in
  check "only structured same-graph data can request an embed"
    (Editor_actions.decode_block_clipboard ~repo:"graph" embed =
       Some (Editor_actions.Clipboard_embed parent)
     && Editor_actions.decode_block_clipboard ~repo:"other" embed = None
     && Editor_actions.decode_block_clipboard ~repo:"graph" ("[[" ^ parent ^ "]]") = None);
  check "Logseq clipboard preserves cut intent, preorder, parent refs and properties"
    (cut && maps = [parent_block; block child "Child" [Wire.kw "block/parent", parent_ref]]);
  (* frontend.handler.common-test: copied block payloads keep the
     original raw title even when the fetched entity also carries a
     display-resolved title. *)
  let raw_title_block =
    block parent "rendered title"
      [ Wire.kw "block/raw-title", Wire.String "raw title" ]
  in
  let copied_title data =
    match Editor_actions.decode_block_clipboard ~repo:"graph" data with
    | Some (Editor_actions.Clipboard_blocks (_, [ copied ])) ->
        Wire.map_get_string copied "block/title"
    | _ -> None
  in
  check "structured clipboard uses raw titles instead of display titles"
    (copied_title
       (Editor_actions.encode_block_clipboard ~repo:"graph" ~cut:false
          [ raw_title_block ])
     = Some "raw title");
  check "structured clipboard keeps titles without raw titles"
    (copied_title
       (Editor_actions.encode_block_clipboard ~repo:"graph" ~cut:false
          [ block parent "plain title" [] ])
     = Some "plain title");
  (* frontend.handler.editor-test/copied-blocks-exclude-render-only-identity-fields *)
  let render_only_block =
    block child "child"
      [ Wire.kw "db/id", Wire.Int 10
      ; Wire.kw "block/raw-title", Wire.String "child"
      ; Wire.kw "block/parent", Wire.Map
          [ Wire.kw "db/id", Wire.Int 9; Wire.kw "block/uuid", Wire.Uuid parent ]
      ; Wire.kw "block/parent-id", Wire.Int 9
      ; Wire.kw "block/parent-uuid", Wire.Uuid parent
      ; Wire.kw "block/page-id", Wire.Int 1
      ; Wire.kw "block/page-uuid", Wire.Uuid parent
      ; Wire.kw "block.temp/has-children?", Wire.Bool false ]
  in
  let copied_fields data =
    match Editor_actions.decode_block_clipboard ~repo:"graph" data with
    | Some (Editor_actions.Clipboard_blocks (_, [ Wire.Map fields ])) -> fields
    | _ -> []
  in
  let copied_fields =
    copied_fields
      (Editor_actions.encode_block_clipboard ~repo:"graph" ~cut:false
         [ render_only_block ])
  in
  let has_field name = List.exists (fun (key, _) -> key = Wire.kw name) copied_fields in
  check "structured clipboard excludes render-only identity fields"
    (has_field "db/id" && has_field "block/uuid" && has_field "block/title"
     && has_field "block/parent"
     && not (has_field "block/raw-title")
     && not (has_field "block/parent-id")
     && not (has_field "block/parent-uuid")
     && not (has_field "block/page-id")
     && not (has_field "block/page-uuid")
     && not (has_field "block.temp/has-children?"));
  check "paste_blocks op"
    (match
       op_name_args (Outliner_ops.paste_blocks maps "tgt"
                       ~cut ~sibling:true ~replace_empty:true)
     with
     | Some ("insert-blocks", [ Wire.Array _; Wire.Uuid "tgt"; Wire.Map _ as m ]) ->
         Wire.get m "outliner-op" = Some (Wire.Keyword "paste")
         && Wire.get m "replace-empty-target?" = Some (Wire.Bool true)
     | _ -> false);
  (* move ops *)
  check "move_blocks sibling"
    (match
       op_name_args (Outliner_ops.move_blocks [ "a" ] "t" ~sibling:true)
     with
     | Some ("move-blocks", [ _; Wire.Uuid "t"; Wire.Map _ as m ]) ->
         Wire.get m "sibling?" = Some (Wire.Bool true)
     | _ -> false);
  check "move_blocks bottom"
    (match op_name_args (Outliner_ops.move_blocks_bottom [ "a" ] "t") with
     | Some ("move-blocks", [ _; _; Wire.Map _ as m ]) ->
         Wire.get m "bottom?" = Some (Wire.Bool true)
         && Wire.get m "sibling?" = Some (Wire.Bool false)
     | _ -> false);
  check "move_up_down"
    (match op_name_args (Outliner_ops.move_up_down [ "a" ] true) with
     | Some ("move-blocks-up-down", [ _; Wire.Bool true ]) -> true
     | _ -> false);
  check "indent_outdent parent-original"
    (match
       op_name_args
         (Outliner_ops.indent_outdent ~logical:false ~parent_original:"po" [ "a" ] true)
     with
     | Some ("indent-outdent-blocks", [ _; Wire.Bool true; Wire.Map _ as m ]) ->
         Option.is_some (Wire.get m "parent-original")
     | _ -> false)

let test_outliner_ops4 () =
  check "collapse_expand op"
    (match op_name_args (Outliner_ops.collapse_expand [ "u", true ]) with
     | Some ("collapse-expand-blocks", [ Wire.List [ m ]; _ ]) ->
         Wire.get m "block/collapsed?" = Some (Wire.Bool true)
     | _ -> false);
  check "create_page op"
    (match op_name_args (Outliner_ops.create_page "t") with
     | Some ("create-page", [ _; Wire.Map _ as m ]) ->
         Wire.get m "split-namespace?" = Some (Wire.Bool true)
     | _ -> false);
  check "create_class op"
    (match op_name_args (Outliner_ops.create_class "t") with
     | Some ("create-page", [ _; Wire.Map _ as m ]) ->
         Wire.get m "class?" = Some (Wire.Bool true)
     | _ -> false);
  check "set_block_property op"
    (match
       op_name_args (Outliner_ops.set_block_property "u" "p" (Wire.Int 1))
     with
     | Some ("set-block-property", [ Wire.Uuid "u"; Wire.Keyword "p"; Wire.Int 1 ]) ->
         true
     | _ -> false);
  check "batch_set_property entity-id"
    (match
       op_name_args
         (Outliner_ops.batch_set_property [ "a" ] "p" (Wire.Int 2)
            ~entity_id:true)
     with
     | Some ("batch-set-property", [ _; _; _; Wire.Map _ as m ]) ->
         Wire.get m "entity-id?" = Some (Wire.Bool true)
     | _ -> false);
  check "apply_template op"
    (match op_name_args (Outliner_ops.apply_template "t" "x") with
     | Some ("apply-template", [ Wire.Uuid "t"; Wire.Uuid "x"; Wire.Map _ as m ]) ->
         Wire.get m "replace-empty-target?" = Some (Wire.Bool true)
     | _ -> false)

let test_asset_alignment_menu () =
  check "asset alignment writes the schema keyword value"
    (match op_name_args (Asset_dom.align_op "u" "center") with
     | Some ("set-block-property", [ Wire.Uuid "u"
                                   ; Wire.Keyword "logseq.property.asset/align"
                                   ; Wire.Keyword "center" ]) ->
         true
     | _ -> false);
  check "asset alignment choices form one single-selection group"
    (match Asset_dom.alignment_menu_items "u" (Some "center") with
     | [ Views_popup.MCheckGroup (left_group, _, left_checked, _)
       ; Views_popup.MCheckGroup (center_group, _, center_checked, _)
       ; Views_popup.MCheckGroup (right_group, _, right_checked, _)
       ] ->
         left_group = center_group && center_group = right_group
         && not left_checked && center_checked && not right_checked
     | _ -> false)

let test_asset_resize_width () =
  (* centered images grow symmetrically around the column center, so the
     width delta is twice the pointer travel — this is what keeps the
     dragged handle coherent with the re-centered preview *)
  check "centered resize doubles the right-handle pointer delta"
    (Asset_dom.drag_width ~centered:true ~side:`Right ~start_x:100. ~x:150. ~start_w:200.
     = 300.);
  check "centered resize doubles the left-handle pointer delta"
    (Asset_dom.drag_width ~centered:true ~side:`Left ~start_x:150. ~x:100. ~start_w:200.
     = 300.);
  check "non-centered resize tracks the pointer delta one to one"
    (Asset_dom.drag_width ~centered:false ~side:`Right ~start_x:100. ~x:150. ~start_w:200.
     = 250.);
  check "non-centered resize shrinks when the handle moves inward"
    (Asset_dom.drag_width ~centered:false ~side:`Right ~start_x:100. ~x:80. ~start_w:200.
     = 180.);
  check "resize width is floored at 60px"
    (Asset_dom.drag_width ~centered:true ~side:`Right ~start_x:100. ~x:500. ~start_w:200.
     = 1000.
     && Asset_dom.drag_width ~centered:false ~side:`Right ~start_x:100. ~x:0. ~start_w:100.
        = 60.)

let test_outliner_ops5 () =
  (* collect_collapsed walks children for block/collapsed? *)
  let w =
    wmap
      [ ("block/uuid", Wire.Uuid "p")
      ; ( "block/children"
        , Wire.Array
            [ wmap
                [ ("block/uuid", Wire.Uuid "c1")
                ; ("block/collapsed?", Wire.Bool true) ]
            ; wmap
                [ ("block/uuid", Wire.Uuid "c2")
                ; ("block/collapsed?", Wire.Bool false) ] ]) ]
  in
  let set = Outliner_ops.collect_collapsed Editor_state.String_set.empty w in
  check "collect_collapsed"
    (Editor_state.String_set.mem "c1" set
    && not (Editor_state.String_set.mem "c2" set));
  check "internal_tag_ident"
    (Outliner_ops.internal_tag_ident "logseq.class/Page"
    && not (Outliner_ops.internal_tag_ident "user.class/x"));
  check "tag_hidden"
    (Decode.tag_hidden
       (wmap [ ("block/hidden?", Wire.Bool true) ])
    && Decode.tag_hidden
         (wmap [ ("logseq.property.class/hide-from-node", Wire.Bool true) ])
    && not (Decode.tag_hidden (wmap [ "block/hidden?", Wire.Bool true
                                    ; "logseq.property.class/hide-from-node", Wire.Bool false ]))
    && not (Decode.tag_hidden (wmap [])));
  let mixed = Decode.block_of_wire (wmap [
    "block/tags", Wire.Array [
      Wire.Keyword "logseq.class/Asset";
      wmap ["db/id", Wire.Int 1; "db/ident", Wire.kw "logseq.class/Math-block";
            "block/title", Wire.String "Math"; "logseq.property.class/hide-from-node", Wire.Bool true];
      wmap ["db/id", Wire.Int 2; "db/ident", Wire.kw "user.class/Topic";
            "block/title", Wire.String "Topic name"; "block/uuid", Wire.Uuid "topic";
            "logseq.property.class/hide-from-node", Wire.Bool false]]]) in
  check "Only titled, visible tags contribute chip labels and identities"
    (mixed.block_tag_idents = ["logseq.class/Math-block"; "user.class/Topic"]
     && mixed.block_tags = ["Topic name"] && mixed.block_chip_idents = ["user.class/Topic"]
     && mixed.block_tag_uuids = ["topic"] && mixed.block_tag_db_ids = [2]);
  let tagged =
    { (block ~children:[ { (block "k" "c") with Model.block_tag_ids = [ 3 ] } ]
         "r" "p")
      with Model.block_tag_ids = [ 1; 2 ] }
  in
  eq "collect_tag_ids" [ 3; 2; 1 ]
    (Outliner_ops.collect_tag_ids [] tagged)
    (fun xs -> String.concat "," (List.map string_of_int xs));
  check "ancestors_of"
    (Outliner_ops.ancestors_of
       { (page []) with Model.page_db_id = Some 9 }
     = [ 9 ]
    && Outliner_ops.ancestors_of (page []) = [])

(* ---- Cmdk_state pure helpers ---- *)

let cmdk_item ?(act = Cmdk_state.Open_page "u") ititle : Cmdk_state.item =
  { ikey = "k-" ^ ititle; idx = -1; gid = Cmdk_state.G_nodes
  ; ititle; info = None; header = None; iicon = None; inline_icon = None; isc = ""
  ; ibadge = Cmdk_state.No_badge; act; ihl = false; imouse = false
  ; iq = "" }

let cmdk_group gid items : Cmdk_state.group =
  { Cmdk_state.gid = gid; gtitle = "g"; gitems = items; gtotal = 0
  ; glimit = 0; gexpanded = false; gfilter_active = false }

let test_cmdk_items () =
  Cmdk_state.install (Cmdk_host.services ());
  eqi "nodes_limit default" 10 (Cmdk_state.nodes_limit false []);
  eqi "nodes_limit move" 20 (Cmdk_state.nodes_limit true []);
  eqi "nodes_limit expanded" 100
    (Cmdk_state.nodes_limit true [ Cmdk_state.G_nodes ]);
  eqi "current_page_limit" 10 (Cmdk_state.current_page_limit []);
  eqi "current_page_limit expanded" 100
    (Cmdk_state.current_page_limit [ Cmdk_state.G_current_page ]);
  check "create empty q" (Cmdk_state.create_items "  " = []);
  check "create hidden name" (Cmdk_state.create_items "config.edn" = []);
  check "create bare hash" (Cmdk_state.create_items "#" = []);
  (match Cmdk_state.create_items "New Page" with
   | [ it ] ->
       check "create page item"
         (it.Cmdk_state.ititle = "Create page"
         && it.info = Some "Create page called 'New Page'"
         && it.act = Cmdk_state.Create_page "New Page")
   | _ -> check "create page item" false);
  (match Cmdk_state.create_items "#mytag" with
   | [ it ] ->
       check "create tag item"
         (it.ititle = "Create tag"
         && it.act = Cmdk_state.Create_tag "mytag")
   | _ -> check "create tag item" false);
  check "create tag strips the entire leading hash prefix"
    (match Cmdk_state.create_items "##mytag" with
     | [ it ] -> it.act = Cmdk_state.Create_tag "mytag"
     | _ -> false);
  (* filter rows: leading current-page row only when a page is current *)
  eqi "filters no page" 5 (List.length (Cmdk_state.filter_items ()));
  let saved_model = !model_stub in
  set_route (Model.Page "x");
  set_page (Some (page []));
  let fs = Cmdk_state.filter_items () in
  check "filters with page"
    (List.length fs = 6
    && (List.hd fs).Cmdk_state.act
       = Cmdk_state.Set_filter Cmdk_state.G_current_page);
  model_stub := saved_model;
  let paths = [ "logseq/config.edn"; "logseq/custom.css"; "pages/Custom.md" ] in
  check "file items ignore a blank query"
    (Cmdk_state.file_items paths "" = []);
  check "file items match graph files and exclude Markdown"
    (List.map (fun (it : Cmdk_state.item) -> it.act)
       (Cmdk_state.file_items paths "custom")
     = [ Cmdk_state.Open_file "logseq/custom.css" ])

let test_cmdk_rows () =
  let crumb =
    wmap
      [ ( "block.temp/breadcrumb"
        , Wire.List
            [ wmap [ ("block/title", Wire.String "P") ]
            ; wmap [ ("block/title", Wire.String "C") ] ]) ]
  in
  eqs "breadcrumb joined" "P / C"
    (Option.value (Cmdk_state.breadcrumb_of crumb) ~default:"");
  let id = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" in
  let ancestors = Wire.Array
      [wmap ["block/title", Wire.String {js|旅行|js}];
       wmap ["block/title", Wire.String ({js|서울 [[“東京”]] [[|js} ^ id ^ "]]")]] in
  let refs = Wire.Map [Wire.Uuid id, Wire.String {js|京都|js}] in
  let result = wmap ["block.temp/breadcrumb", ancestors;
                     "block.temp/breadcrumb-ref-titles", refs] in
  eqs "search shows resolved page titles in multilingual paths"
    {js|旅行 / 서울 [[“東京”]] [[京都]]|js}
    (Option.get (Cmdk_state.breadcrumb_of result));
  let leaf = "bbbbbbbb-bbbb-cccc-dddd-eeeeeeeeeeee" in
  let nested entries = Title_refs.breadcrumb_titles ~refs:(Some (Wire.Map entries))
      (Wire.Array [wmap ["block/title", Wire.String ("[[" ^ id ^ "]]")]]) in
  let outer = Wire.Uuid id, Wire.String ("[[" ^ leaf ^ "]] bar") in
  let inner = Wire.Uuid leaf, Wire.String "foo" in
  List.iter (fun refs ->
    check "nested breadcrumbs are independent of reference map order"
      (nested refs = ["[[[[foo]] bar]]"])) [[inner; outer]; [outer; inner]];
  check "cyclic breadcrumb references stop at the repeated target"
    (nested [Wire.Uuid id, Wire.String ("[[" ^ id ^ "]]")] = ["[[[[" ^ id ^ "]]]]"]);
  check "breadcrumb absent"
    (Cmdk_state.breadcrumb_of (wmap []) = None);
  let row =
    wmap
      [ ("block/uuid", Wire.Uuid "bu")
      ; ("block/title", Wire.String "T")
      ; ("page?", Wire.Bool true) ]
  in
  let it = Cmdk_state.item_of_row row 0 in
  check "row page item"
    (it.Cmdk_state.iicon = Some (Node_icon.tabler "file") && it.act = Cmdk_state.Open_page "bu"
    && it.ititle = "T" && it.header = None);
  let property =
    wmap
      [ ("logseq.property/built-in?", Wire.Bool true)
      ; ("block/tags", Wire.List [ Wire.Keyword "logseq.class/Property" ])
      ; ("block/title", Wire.String (Cmdk_state.pfts_open ^ "Deadline" ^ Cmdk_state.pfts_close))
      ; ("block.temp/original-title", Wire.String "Deadline") ]
  in
  check "Cmd+K keeps only exact matches for highlighted built-in properties"
    (Cmdk_state.keep_cmdk_row "Deadline" property
     && not (Cmdk_state.keep_cmdk_row "Dead" property));
  let brow =
    wmap
      [ ("block/uuid", Wire.Uuid "bu2")
      ; ("block.temp/original-title", Wire.String "B")
      ; ("page?", Wire.Bool false)
      ; ( "block.temp/breadcrumb"
        , Wire.List [ wmap [ ("block/title", Wire.String "P") ] ]) ]
  in
  let ib = Cmdk_state.item_of_row brow 3 in
  check "row block item"
    (ib.iicon = Some (Node_icon.tabler "point-filled") && ib.act = Cmdk_state.Open_block "bu2"
    && ib.header = Some "P" && ib.ikey = "node-bu2-3");
  (* current-page badge needs the page route + loaded page *)
  let saved_model = !model_stub in
  set_route (Model.Page "x");
  set_page (Some (page []));
  check "badge page on current page"
    (Cmdk_state.badge_of row true "p" = Cmdk_state.Text_badge);
  check "badge block on current page"
    (Cmdk_state.badge_of (wmap [ ("block/page", Wire.Uuid "p") ]) false "x"
     = Cmdk_state.Header_badge);
  check "badge other page"
    (Cmdk_state.badge_of row true "other" = Cmdk_state.No_badge);
  model_stub := saved_model;
  (* search opts *)
  let so = Cmdk_state.search_opts ~dev:true true 20 in
  check "search_opts move-mode"
    (Wire.get so "page-only?" = Some (Wire.Bool true)
    && Wire.get so "limit" = Some (Wire.Int 20)
    && Wire.get so "dev?" = Some (Wire.Bool true));
  check "search_opts normal"
    (Wire.get (Cmdk_state.search_opts ~dev:false false 10) "page-only?" = None)

let test_cmdk_view () =
  (* hl matching uses idx — items only get real indices via renumber *)
  let i1 = { (cmdk_item "one") with Cmdk_state.idx = 0 }
  and i2 = { (cmdk_item "two") with Cmdk_state.idx = 1 } in
  let g1 = cmdk_group Cmdk_state.G_nodes [ i1; i2 ] in
  let v =
    { Cmdk_state.initial_view with
      groups = [ g1 ]; hl = 1; mouse = true; input = "q"
    ; filter = Some Cmdk_state.G_nodes }
  in
  let dv = Cmdk_state.decorate v in
  let g = List.hd dv.Cmdk_state.groups in
  check "decorate bakes filter + mouse + iq"
    (g.gfilter_active
    && List.for_all
         (fun (it : Cmdk_state.item) -> it.imouse && it.iq = "q")
         g.gitems);
  check "decorate bakes hl"
    ((List.nth g.gitems 1).ihl && not (List.hd g.gitems).ihl);
  (* renumber assigns flat indices across groups *)
  let g2 = cmdk_group Cmdk_state.G_commands [ cmdk_item "three" ] in
  let re = Cmdk_state.renumber [ g1; g2 ] in
  check "renumber across groups"
    ((List.hd (List.nth re 1).gitems).idx = 2);
  eqi "flat_items" 2
    (Array.length
       (Cmdk_state.flat_items { v with groups = [ g1 ] }));
  check "item_at"
    (match Cmdk_state.item_at { v with groups = [ g1 ] } 1 with
     | Some it -> it.ititle = "two"
     | None -> false);
  check "item_at oob" (Cmdk_state.item_at v 99 = None);
  check "dom key stable on hl"
    (Cmdk_state.item_dom_key i1
     = Cmdk_state.item_dom_key { i1 with ihl = true });
  check "dom key differs per item"
    (Cmdk_state.item_dom_key i1 <> Cmdk_state.item_dom_key i2);
  check "dom key stable"
    (Cmdk_state.item_dom_key i1 = Cmdk_state.item_dom_key i1);
  check "highlight identity survives result positions"
    (Cmdk_state.same_item_identity
       { i1 with Cmdk_state.ikey = "node-u-0" }
       { i1 with Cmdk_state.ikey = "node-u-4" });
  check "highlight identity rejects another target"
    (not
       (Cmdk_state.same_item_identity i1
          { i1 with Cmdk_state.act = Cmdk_state.Open_page "other" }));
  (* node_exists suppresses the Create row *)
  let source_rows =
    [ wmap [ "block/uuid", Wire.Uuid "u"
           ; "block.temp/original-title", Wire.String "two"
           ; "page?", Wire.Bool true ] ]
  in
  check "node_exists" (Cmdk_state.node_exists ~source_rows "Two" [ i2 ]);
  check "node_exists miss" (not (Cmdk_state.node_exists "nope" [ i2 ]));
  check "node_exists only pages"
    (not
       (Cmdk_state.node_exists "two"
          [ { i2 with act = Cmdk_state.Open_block "x" } ]));
  (* upsert_create placement *)
  let v2 =
    Cmdk_state.upsert_create
      { Cmdk_state.initial_view with input = "x"; groups = [ g1 ] }
  in
  check "upsert create follows the first matching item unfiltered"
    (List.length v2.groups = 1
    && List.map (fun (it : Cmdk_state.item) -> it.gid) (List.hd v2.groups).gitems
       = [ Cmdk_state.G_nodes; Cmdk_state.G_create; Cmdk_state.G_nodes ]);
  let v3 =
    Cmdk_state.upsert_create
      { Cmdk_state.initial_view with input = "x"; groups = [ g1 ]
                                   ; filter = Some Cmdk_state.G_nodes }
  in
  check "upsert create follows the first matching item when filtered"
    (List.length v3.groups = 1
    && List.map (fun (it : Cmdk_state.item) -> it.gid) (List.hd v3.groups).gitems
       = [ Cmdk_state.G_nodes; Cmdk_state.G_create; Cmdk_state.G_nodes ]);
  let source_row title = wmap
    ["block/uuid", Wire.Uuid title; "page?", Wire.Bool true;
     "block.temp/original-title", Wire.String title] in
  List.iter (fun (query, titles, expected) ->
    let source_rows = List.map source_row titles in
    let result = Cmdk_state.upsert_create ~source_rows
      {Cmdk_state.initial_view with input = query;
        groups = [cmdk_group Cmdk_state.G_nodes
          (List.mapi (fun index row -> Cmdk_state.item_of_row row index) source_rows)]} in
    check ("Master Source creation ordering: " ^ query ^ " / " ^ String.concat "," titles)
      (List.concat_map (fun (group : Cmdk_state.group) ->
        List.map (fun (item : Cmdk_state.item) -> item.gid) group.gitems) result.groups = expected))
    ["Source", ["Source archive"; "Source notes"],
        [Cmdk_state.G_nodes; Cmdk_state.G_create; Cmdk_state.G_nodes];
     "Source", ["Source"; "Source archive"], [Cmdk_state.G_nodes; Cmdk_state.G_nodes];
     "Source", [], [Cmdk_state.G_create];
     "", [], []]

let test_cmdk_filter_dispatch ~finish =
  let module C = Cmdk_state in
  let previous_services = !C.services_ref in
  let timers = ref [] and searches = ref [] in
  let scheduler = Signal.scheduler () in
  let settle f = ignore (Ui_services.timers_timeout f 0) in
  let held_search, release_search, _ = Ui_task.pending () in
  let row uuid = wmap ["block/uuid", Wire.Uuid uuid;
    "block/title", Wire.String uuid; "page?", Wire.Bool false] in
  let services = { (Cmdk_host.services ()) with
    repo = (fun () -> Some "cmdk-fixture");
    route_is_page = (fun () -> true); route_page_uuid = (fun () -> Some "zoom-b");
    set_input_value = (fun _ -> ()); focus_search_input = (fun () -> ());
    set_timeout = (fun f ms -> timers := (ms, f) :: !timers);
    scroll_row_index = (fun _ -> ());
    reset_search_scroll = (fun () -> ());
    invoke = (fun name args ->
      let answer = match name, args with
        | "thread-api/pull", _ ->
            wmap ["block/uuid", Wire.Uuid "zoom-b";
              "block/page", wmap ["block/uuid", Wire.Uuid "page-p"]]
        | "thread-api/search-blocks", [_; Wire.String q; opts] ->
            searches := (q, opts) :: !searches;
            let uuid, total =
              if Wire.get opts "page" = Some (Wire.String "page-p") then "page-hit", 23
              else if Wire.get opts "code-only?" = Some (Wire.Bool true) then "code-hit", 31
              else "global-hit", 100 in
            wmap ["items", Wire.Array [row uuid]; "matched-count", Wire.Int total]
        | _ -> Wire.Array [] in
      if (match name, args with
        | "thread-api/search-blocks", [_; Wire.String "held"; _] -> true
        | _ -> false) then held_search else Ui_task.resolve answer) } in
      C.services_ref := Some services;
      let st = C.make ~register:false scheduler services in
      let dispatch_filter gid q =
        C.set st { C.initial_view with open_ = true; input = q };
        C.run_item st (cmdk_item ~act:(C.Set_filter gid) "filter");
        if gid = C.G_current_page || gid = C.G_codes then (
          C.on_input st "needle";
          List.iter (fun (ms, f) -> if ms = C.search_debounce_ms then f ()) (List.rev !timers)) in
      dispatch_filter C.G_current_page "";
      settle (fun () ->
      check "Current-page dispatch resolves a zoom root to its page and retains scoped count"
        (List.exists (fun (g : C.group) -> g.gid = C.G_current_page && g.gtotal = 23
           && List.exists (fun (it : C.item) -> it.act = C.Open_block "page-hit") g.gitems)
           (C.get st).groups);
      dispatch_filter C.G_codes "";
      settle (fun () ->
      check "Codes dispatch loads code results with an independent matched count"
        (List.exists (fun (g : C.group) -> g.gid = C.G_codes && g.gtotal = 31
           && List.exists (fun (it : C.item) -> it.act = C.Open_block "code-hit") g.gitems)
           (C.get st).groups);
      dispatch_filter C.G_commands "toggle";
      eqs "Plain-query filter dispatch retains the complete input" "toggle" (C.get st).input;
      dispatch_filter C.G_commands "toggle /comm";
      eqs "Slash filter dispatch retains the query prefix" "toggle" (C.get st).input;
      let filters = C.group_order {C.initial_view with edited = true} "toggle /comm" [] 0 in
      check "Slash suffix narrows filter choices"
        (match List.find_opt (fun (g : C.group) -> g.gid = C.G_filters) filters with
         | Some g -> List.map (fun (it : C.item) -> it.act) g.gitems = [C.Set_filter C.G_commands]
         | None -> false);
      dispatch_filter C.G_themes "";
      settle (fun () ->
      check "Themes dispatch includes the default theme"
        (List.exists (fun (g : C.group) -> g.gid = C.G_themes
           && List.exists (fun (it : C.item) -> it.ititle = services.i18n "theme/logseq-default") g.gitems)
           (C.get st).groups);
      C.set st {C.initial_view with open_ = true; hl = 3; mouse = true};
      searches := []; timers := [];
      C.on_input st "first"; C.on_input st "last";
      check "Input dispatch resets navigation and defers search"
        ((C.get st).hl = -1 && not (C.get st).mouse && !searches = []);
      List.iter (fun (ms, f) -> if ms = C.search_debounce_ms then f ()) (List.rev !timers);
      settle (fun () ->
      check "Only the latest debounced input produces results"
        (List.map fst !searches = ["last"] && (C.get st).input = "last");
      let type_and_debounce input =
        timers := [];
        C.on_input st input;
        List.iter (fun (ms, f) -> if ms = C.search_debounce_ms then f ()) !timers in
      searches := [];
      type_and_debounce "held";
      settle (fun () ->
      type_and_debounce "intermediate";
      type_and_debounce "latest";
      check "Pending search keeps input responsive and replaces queued searches"
        (List.map fst !searches = ["held"] && (C.get st).input = "latest");
      release_search (wmap ["items", Wire.Array [row "stale-hit"]; "matched-count", Wire.Int 1]);
      settle (fun () ->
      check "Finishing an old search runs only the latest query"
        (List.map fst !searches = ["latest"; "held"]
         && !(st.source_query) = "latest");
      C.services_ref := previous_services;
      Signal.stabilize scheduler;
      finish ()))))) )

let test_cmdk_search_completion ~finish =
  let module C = Cmdk_state in
  let previous_services = !C.services_ref and previous_model = !Runtime.read_model in
  let scheduler = Signal.scheduler () in
  let searches = ref [] in
  let page = wmap [ "block/uuid", Wire.Uuid "match"
                  ; "block/title", Wire.String "Needle result"
                  ; "page?", Wire.Bool true ] in
  let services =
    { (Cmdk_host.services ()) with
      repo = (fun () -> Some "cmdk-fixture")
    ; set_timeout = (fun f _ -> f ())
    ; reset_search_scroll = (fun () -> ())
    ; invoke = (fun name args ->
        match name, args with
        | "thread-api/search-navigation", [_; Wire.String "needle"; _] ->
            Ui_task.resolve (Wire.Array [page])
        | "thread-api/search-blocks", [_; Wire.String q; _] ->
            searches := q :: !searches;
            (match q with
             | "missing" -> failwith "dispatch failed"
             | "needle" -> Ui_task.reject (Failure "search failed")
             | _ ->
                 let model = Runtime.model () in
                 Runtime.read_model := (fun () ->
                     { model with context_revision = model.context_revision + 1 });
                 Ui_task.resolve (Wire.Array [page]))
        | _ -> Ui_task.resolve (Wire.Array [])) }
  in
  C.services_ref := Some services;
  let st = C.make ~register:false scheduler services in
  let settle f = ignore (Ui_services.timers_timeout f 0) in
  let has_create v =
    Array.exists (fun (it : C.item) ->
        match it.act with C.Create_page _ | C.Create_tag _ -> true | _ -> false)
      (C.flat_items v)
  in
  let opens_match v =
    Option.map (fun (it : C.item) -> it.act) (C.highlighted_item v)
    = Some (C.Open_page "match")
  in
  C.set st { C.initial_view with open_ = true };
  C.on_input st "missing";
  C.run_highlighted st;
  settle (fun () ->
      let v = C.get st in
      check "Dispatch failure settles without creating or replaying Enter"
        (v.open_ && v.results_query = "missing" && not (has_create v)
         && !(st.pending_enter) = None);
      C.on_input st "needle";
      settle (fun () ->
          let v = C.get st in
          check "A rejected full search retains the matching page and hides creation"
            (v.results_query = "needle" && opens_match v && not (has_create v));
          C.on_input st "Need";
          settle (fun () ->
              let v = C.get st in
              check "A context update during search still publishes the current match"
                (v.results_query = "Need" && opens_match v && has_create v);
              check "Each query dispatches one full search"
                (List.rev !searches = ["missing"; "needle"; "Need"]);
              Runtime.read_model := previous_model;
              C.services_ref := previous_services;
              Signal.stabilize scheduler;
              finish ())))

let test_cmdk_enter_pending ~finish =
  let module C = Cmdk_state in
  let previous_services = !C.services_ref in
  let previous_hash = Ui_services.nav_hash () in
  let scheduler = Signal.scheduler () in
  let base = Cmdk_host.services () in
  let timers = ref [] and created = ref [] in
  let files, release_files, _ = Ui_task.pending () in
  let hit_search, release_hit, _ = Ui_task.pending () in
  let create_search, _, _ = Ui_task.pending () in
  let row uuid title =
    wmap
      [ "block/uuid", Wire.Uuid uuid
      ; "block/title", Wire.String title
      ; "page?", Wire.Bool true ]
  in
  let services =
    { base with
      repo = (fun () -> Some "cmdk-fixture")
    ; exit_edit = (fun () -> ())
    ; mark_nav = (fun () -> ())
    ; nav_hash = Fun.id
    ; set_input_value = (fun _ -> ())
    ; focus_search_input = (fun () -> ())
    ; focus_input_init = (fun _ -> ())
    ; scroll_row_index = (fun _ -> ())
    ; reset_search_scroll = (fun () -> ())
    ; set_timeout = (fun f ms -> timers := (ms, f) :: !timers)
    ; create_page_op =
        (fun title ->
          created := title :: !created;
          base.create_page_op title)
    ; invoke =
        (fun name args ->
          match name, args with
          | "thread-api/q", _ -> files
          | "thread-api/search-navigation", [_; Wire.String "needle"; _] -> hit_search
          | "thread-api/search-navigation", [_; Wire.String "brand new"; _] -> create_search
          | "thread-api/search-blocks", [_; Wire.String "brand new"; _] -> create_search
          | "thread-api/search-blocks", [_; Wire.String _; _] ->
              Ui_task.resolve (wmap [ "items", Wire.Array []; "matched-count", Wire.Int 0 ])
          | _ -> Ui_task.resolve (Wire.Array [])) }
  in
  C.services_ref := Some services;
  let st = C.make ~register:false scheduler services in
  let fire_debounce () =
    List.iter
      (fun (ms, f) -> if ms = C.search_debounce_ms then f ())
      (List.rev !timers)
  in
  let cancel_pending label cancel =
    let other = C.make ~register:false scheduler services in
    C.set other { C.initial_view with open_ = true; filter = Some C.G_nodes };
    C.on_input other "brand new";
    C.run_highlighted other;
    cancel other;
    check label (!(other.pending_enter) = None && !created = []);
    C.close other
  in
  cancel_pending "Changing input cancels deferred Enter" (fun s -> C.on_input s "changed");
  cancel_pending "Dismissing a filter cancels deferred Enter" (fun s -> ignore (C.clear_or_close s));
  cancel_pending "Hovering Create cannot redirect an earlier Enter" (fun s -> C.set_hl s 0 true);
  let locked = C.make ~register:false scheduler services in
  C.set locked { C.initial_view with open_ = true; input = "needle" };
  let refresh ids =
    let rows = List.map (fun uuid -> row uuid "Needle result") ids in
    C.apply_results ~keep_highlight:true ~source_rows:rows locked "needle" false []
      (List.mapi (fun i w -> C.item_of_row w i) rows) (List.length rows)
  in
  refresh ["a"; "b"];
  (* Create sits between the first two page rows. *)
  C.move_hl locked 1;
  C.move_hl locked 1;
  refresh ["b"; "a"];
  check "Arrow selection follows its UUID"
    (Option.map (fun (it : C.item) -> it.act) (C.highlighted_item (C.get locked))
     = Some (C.Open_page "b"));
  refresh ["a"];
  refresh ["a"; "c"];
  check "Missing UUID stays unselected across later refreshes"
    (C.highlighted_item (C.get locked) = None);
  C.set st { C.initial_view with open_ = true };
  let repo = ref "first" in
  let stale = C.make ~register:false scheduler { services with repo = (fun () -> Some !repo) } in
  C.set stale { C.initial_view with open_ = true; input = "needle" };
  C.refresh stale;
  repo := "second";
  C.on_composition st true;
  C.on_input st {js|针|js};
  C.run_highlighted st;
  check "IME composition cannot queue an open or create"
    (!created = [] && !(st.pending_enter) = None && (C.get st).open_);
  C.on_input st "needle";
  C.on_composition st false;
  C.run_highlighted st;
  check "Fast Enter is held instead of creating while search is pending"
    (!created = [] && !(st.C.pending_enter) <> None && (C.get st).open_);
  release_hit
    (wmap
       [ "items", Wire.Array [ row "page-hit" "Needle" ]
       ; "matched-count", Wire.Int 1 ]);
  ignore (Ui_services.timers_timeout (fun () ->
      check "Fast Enter opens the alias owner before body and file results"
        (!created = [] && not (C.get st).open_
         && Str_util.contains (Ui_services.nav_hash ()) "page/page-hit");
      fire_debounce ();
      release_files (Wire.Array [ Wire.String "needle.pdf" ]);
      ignore (Ui_services.timers_timeout (fun () ->
      check "A graph switch discards the old graph's pending rows"
        (not (Array.exists (fun (it : C.item) -> it.act = C.Open_page "page-hit")
                (C.flat_items (C.get stale))));
      C.close stale;
      let explicit = C.make ~register:false scheduler services in
      Ui_services.nav_set_hash "#/";
      C.set explicit { C.initial_view with open_ = true };
      C.on_input explicit "brand new";
      C.move_hl explicit 1;
      C.run_highlighted explicit;
      check "Explicit Create cannot bypass an unresolved exact lookup"
        (!created = [] && (C.get explicit).open_);
      C.services_ref := previous_services;
      Ui_services.nav_set_hash previous_hash;
      Signal.stabilize scheduler;
      finish ()) 0)) 0)

let test_cmdk_empty_page_url ~finish =
  let module C = Cmdk_state in
  let capture_window_open : (string -> unit) -> (unit -> unit) =
    [%mel.raw {|function(open) {
      const previous = window.open;
      window.open = open;
      return () => { window.open = previous; };
    }|}] in
  let opened = ref [] in
  let restore = capture_window_open (fun url -> opened := url :: !opened) in
  let services =
    { (Cmdk_host.services ()) with
      repo = (fun () -> Some "cmdk-fixture");
      invoke = (fun _ _ -> Ui_task.resolve (Wire.String "")) } in
  let st = C.make ~register:false (Signal.scheduler ()) services in
  C.set st
    { C.initial_view with open_ = true
    ; groups = [cmdk_group C.G_nodes [cmdk_item "URL fixture"]] };
  C.open_current_item_link st;
  ignore (Ui_services.timers_timeout (fun () ->
      restore ();
      check "An empty stored page URL opens a blank browser page"
        (!opened = ["about:blank"] && (C.get st).open_);
      finish ()) 0)

let test_cmdk_block_reveal ~finish =
  let module C = Cmdk_state in
  let previous_services = !C.services_ref in
  let previous_hash = Ui_services.nav_hash () in
  let scheduler = Signal.scheduler () in
  let original = wmap
    [ "db/id", Wire.Int 10; "block/uuid", Wire.Uuid "block-b"
    ; "block/page", wmap ["block/uuid", Wire.Uuid "page-p"]
    ; "logseq.property/created-from-property", Wire.Int 88
    ; "block/parent", wmap ["block/uuid", Wire.Uuid "wrong-self"] ] in
  let cases =
    [ "Original block gets its page and anchor", `None, false,
        "#/page/page-p?graph-id=graph-g&anchor=ls-block-block-b"
    ; "Property-origin reveal retains the resolved target's own page", `Tagged, false,
        "#/page/page-q?graph-id=graph-g&anchor=ls-block-owner-o"
    ; "Original collapsed ancestors zoom the resolved target", `Tagged, true,
        "#/page/owner-o?graph-id=graph-g"
    ; "Native scalar property parent zooms owner205 instead of child269", `Scalar, true,
        "#/page/owner-o?graph-id=graph-g" ] in
  let rec run = function
    | [] ->
        C.services_ref := previous_services;
        Ui_services.nav_set_hash previous_hash;
        Signal.stabilize scheduler;
        finish ()
    | (label, origin_shape, collapsed, expected) :: rest ->
        Ui_services.nav_set_hash "#/";
        let original_id = if origin_shape = `Scalar then 269 else 10 in
        let original = if origin_shape = `Scalar then
          wmap ["db/id", Wire.Int original_id; "block/uuid", Wire.Uuid "block-b";
            "block/page", Wire.Int 195]
          else original in
        let parents =
          match origin_shape with
          | `None -> []
          | `Scalar ->
            [ wmap ["db/id", Wire.Int 195; "block/uuid", Wire.Uuid "page-p"]
            ; wmap ["db/id", Wire.Int 205; "block/uuid", Wire.Uuid "owner-o";
                "block/page", Wire.Int 195; "block/parent", Wire.Int 195]
            ; wmap ["db/id", Wire.Int 268; "block/uuid", Wire.Uuid "property-value";
                "logseq.property/created-from-property", Wire.Int 267;
                "block/parent", Wire.Int 205; "block/collapsed?", Wire.Bool collapsed] ]
          | `Tagged ->
            [ wmap ["db/id", Wire.Int 20;
                "logseq.property/created-from-property", Wire.Int 88;
                "block/parent", Wire.Tagged ("datascript/Entity", wmap ["db/id", Wire.Int 200])]
            ; wmap ["db/id", Wire.Int 21;
                "logseq.property/created-from-property", Wire.Int 89;
                "block/parent", wmap ["block/uuid", Wire.Uuid "wrong-inner"];
                "block/collapsed?", Wire.Bool collapsed] ]
          in
        let services = { (Cmdk_host.services ()) with
          repo = (fun () -> Some "cmdk-fixture");
          exit_edit = (fun () -> ()); mark_nav = (fun () -> ());
          nav_hash = (fun hash -> hash ^ "?graph-id=graph-g");
          invoke = (fun name args ->
            let answer = match name, args with
              | "thread-api/get-blocks", [_; Wire.Array [request]] ->
                  let id = Option.get (Wire.get request "id") in
                  Wire.Array [wmap ["id", id; "block", original]]
              | "thread-api/get-block-parents", [_; Wire.Int id; Wire.Int 1000] when id = original_id ->
                  (if origin_shape = `Scalar then Wire.List parents else Wire.Array parents)
              | "thread-api/pull", [_; _; Wire.Int 200] ->
                  wmap ["db/id", Wire.Int 200; "block/uuid", Wire.Uuid "owner-o"]
              | "thread-api/pull", [_; _; Wire.Int 205] ->
                  wmap ["db/id", Wire.Int 205; "block/uuid", Wire.Uuid "owner-o"]
              | "thread-api/pull", [_; _; Wire.Array [Wire.Keyword "block/uuid"; Wire.Uuid "owner-o"]] ->
                  wmap ["block/page", Wire.Uuid "page-q"]
              | "thread-api/get-block-page-info", _ ->
                  wmap ["block/uuid", Wire.Uuid "page-p"]
              | _ -> Wire.Nil in
            Ui_task.resolve answer) } in
        C.services_ref := Some services;
        let st = C.make ~register:false scheduler services in
        C.set st {C.initial_view with open_ = true};
        C.run_item st (cmdk_item ~act:(C.Open_block "block-b") "block");
        ignore (Ui_services.timers_timeout (fun () ->
          check label (Ui_services.nav_hash () = expected);
          run rest) 0)
  in
  run cases

let test_cmdk_groups () =
  let gids v q rows total =
    List.map
      (fun (g : Cmdk_state.group) -> g.gid)
      (Cmdk_state.group_order v q rows total)
  in
  let v = Cmdk_state.initial_view in
  check "blank input order"
    (gids v "" [] 0 = [ Cmdk_state.G_recently_updated ]);
  check "blank input order after edit"
    (gids { v with Cmdk_state.edited = true } "" [] 0
     = [ Cmdk_state.G_recently_updated ]);
  check "query order"
    (gids v "abc" [] 0
     = [ Cmdk_state.G_nodes
       ; Cmdk_state.G_recently_updated; Cmdk_state.G_commands
       ; Cmdk_state.G_files; Cmdk_state.G_create; Cmdk_state.G_filters ]);
  check "leading slash order"
    (gids v "/x" [] 0 = [ Cmdk_state.G_filters; Cmdk_state.G_nodes ]);
  check "mid slash order"
    (gids v "a/b" [] 0
     = [ Cmdk_state.G_nodes; Cmdk_state.G_files; Cmdk_state.G_create
       ; Cmdk_state.G_filters ]);
  let vf = { v with filter = Some Cmdk_state.G_commands } in
  check "filtered order"
    (gids vf "abc" [] 0
     = [ Cmdk_state.G_commands; Cmdk_state.G_create ]);
  let rows = [ cmdk_item ~act:(Cmdk_state.Open_page "u") "abc" ] in
  let source_rows =
    [ wmap [ "block/uuid", Wire.Uuid "u"
           ; "block.temp/original-title", Wire.String "abc"
           ; "page?", Wire.Bool true ] ]
  in
  check "existing node drops create"
    (List.map (fun (g : Cmdk_state.group) -> g.gid)
       (Cmdk_state.group_order ~source_rows v "abc" rows 1)
     = [ Cmdk_state.G_nodes; Cmdk_state.G_recently_updated
       ; Cmdk_state.G_commands; Cmdk_state.G_files
       ; Cmdk_state.G_filters ]);
  (match
     List.find_opt
       (fun (g : Cmdk_state.group) -> g.gid = Cmdk_state.G_nodes)
       (Cmdk_state.group_order v "zzz" rows 7)
   with
   | Some g ->
       check "nodes group totals"
         (List.filter (fun (it : Cmdk_state.item) -> it.gid <> Cmdk_state.G_create) g.gitems = rows
         && g.gtotal = 7)
   | None -> check "nodes group totals" false);
  (* command table: no dev entries w/o developer-mode, sorted desc by id *)
  let tbl = Cmdk_state.command_table () in
  check "command_table filters dev"
    (List.for_all (fun (c : Cmdk_services.cmd) -> not c.dev) tbl);
  let ids = List.map (fun (c : Cmdk_services.cmd) -> c.id) tbl in
  check "command_table sorted desc"
    (ids = List.stable_sort (fun a b -> compare b a) ids);
  check "commands_matched blank = all" (Cmdk_state.commands_matched "" = tbl);
  check "commands_matched fuzzy"
    (List.exists
       (fun (c : Cmdk_services.cmd) -> c.id = "editor/move-blocks")
       (Cmdk_state.commands_matched "move blocks"));
  (* G4 command-palette: empty history starts with Toggle wide mode;
     keyboard dispatch must not write commands-history (cljs only
     records palette invoke-command). *)
  Ui_services.storage_remove "commands-history";
  let fresh = Cmdk_state.command_table () in
  check "empty history starts with ui/toggle-wide-mode"
    (match fresh with
     | c :: _ -> c.Cmdk_services.id = "ui/toggle-wide-mode"
     | [] -> false);
  check "palette omits removed go/graph-view"
    (not
       (List.exists
          (fun (c : Cmdk_services.cmd) -> c.id = "go/graph-view")
          fresh));
  Cmdk_state.dispatch_id "go/search-themes";
  Cmdk_state.dispatch_id "go/search-in-page";
  let after_shortcuts = Cmdk_state.command_table () in
  check "shortcut dispatch does not reorder the command palette"
    (match after_shortcuts with
     | c :: _ -> c.Cmdk_services.id = "ui/toggle-wide-mode"
     | [] -> false);
  Ui_services.storage_remove "commands-history"

let test_cmdk_cached_filters () =
  let module C = Cmdk_state in
  let services =
    { (Cmdk_host.services ()) with
      repo = (fun () -> None)
    ; route_is_page = (fun () -> true)
    ; route_page_uuid = (fun () -> Some "page")
    ; set_timeout = (fun run _ -> run ()) }
  in
  let previous_services = !(C.services_ref) in
  C.services_ref := Some services;
  let st = C.make ~register:false (Signal.scheduler ()) services in
  C.set_in st (fun v -> { v with open_ = true });
  C.on_input st "/";
  C.apply_results st "/" false [] [] 0;
  C.move_hl st 1;
  C.run_highlighted st;
  C.on_input st "/co";
  let nodes_active = (C.get st).filter = Some C.G_nodes in
  Option.iter (fun group -> C.toggle_expand st group true) (C.hl_group st);
  for _ = 1 to 5 do C.move_hl st 1 done;
  let highlighted_action () =
    Option.map (fun (item : C.item) -> item.act) (C.highlighted_item (C.get st))
  in
  check "expanding cached Cmd+K filters makes Themes reachable"
    (nodes_active && highlighted_action () = Some (C.Set_filter C.G_themes));
  C.clear_filter st;
  C.on_input st "/";
  C.apply_results st "/" false [] [] 0;
  C.run_item st (cmdk_item ~act:(C.Run "editor/move-blocks") "move");
  C.on_input st "/co";
  let destination = C.Open_page "destination" in
  C.apply_results st "/co" true [] [ cmdk_item ~act:destination "Code" ] 1;
  let first_action = highlighted_action () in
  C.services_ref := previous_services;
  check "moving blocks keeps the destination ahead of cached filters"
    ((C.get st).move_mode && first_action = Some destination)

let test_cmdk_control_arrow_aliases () =
  let module C = Cmdk_state in
  let press ~mac ~expanded key =
    let services =
      { (Cmdk_host.services ()) with
        is_mac = (fun () -> mac);
        repo = (fun () -> None);
        matches_shortcut = (fun _ _ -> false) } in
    let st = C.make ~register:false (Signal.scheduler ()) services in
    let group =
      cmdk_group C.G_nodes (List.map cmdk_item [ "First"; "Second"; "Third" ]) in
    C.set st
      { C.initial_view with open_ = true; input = "match"; hl = 1;
        groups = [ { group with glimit = 3 } ];
        expanded = (if expanded then [ C.G_nodes ] else []) };
    ignore (Cmdk_view.handle_keydown st
      { key; ctrl = true; meta = false; shift = false; alt = false;
        composing = false; query_text_selected = false });
    let view = C.get st in
    (List.mem C.G_nodes view.expanded, view.hl)
  in
  check "Cmd+K Ctrl+N/P use platform-primary arrow behavior"
    (fst (press ~mac:false ~expanded:false "n")
     && not (fst (press ~mac:false ~expanded:true "p"))
     && press ~mac:true ~expanded:false "n" = (false, 2)
     && press ~mac:true ~expanded:false "p" = (false, 0))

let test_cmdk_result_destinations () =
  let module C = Cmdk_state in
  List.iter (fun mac ->
    let opened = ref [] in
    let services = { (Cmdk_host.services ()) with
      is_mac = (fun () -> mac);
      repo = (fun () -> None);
      matches_shortcut = (fun _ _ -> false);
      layout_open_tab_uuid = (fun uuid -> opened := uuid :: !opened) } in
    let st = C.make ~register:false (Signal.scheduler ()) services in
    let results query uuid =
      let hit = cmdk_item ~act:(C.Open_page uuid) query in
      C.set st { C.initial_view with open_ = true; input = "new"; results_query = query;
        hl = 0; groups = [cmdk_group C.G_nodes [hit]] } in
      results "old" "stale";
      ignore (Cmdk_view.handle_keydown st
        { key = "Enter"; ctrl = not mac; meta = mac; shift = false;
          alt = false; composing = false; query_text_selected = false });
      check "Modified Enter never opens a stale result" (!opened = [] && (C.get st).open_);
      let pending = Option.get !(st.pending_enter) in
      results "new" "current";
      pending.enter_fire ();
      check "Deferred Enter keeps its original destination on both platforms"
        (!opened = ["current"] && not (C.get st).open_)) [true; false]

let test_cmdk_whitespace_escape () =
  let module C = Cmdk_state in
  let escape ~move_mode input =
    let services =
      { (Cmdk_host.services ()) with
        repo = (fun () -> None);
        set_input_value = (fun _ -> ()) } in
    let st = C.make ~register:false (Signal.scheduler ()) services in
    C.set st
      { C.initial_view with open_ = true; move_mode; input;
        filter = (if move_mode then Some C.G_nodes else None) };
    ignore (C.clear_or_close st);
    let v = C.get st in
    (v.open_, v.input)
  in
  check "Cmd+K Escape closes whitespace-only queries in one press"
    (escape ~move_mode:false "   " = (false, "")
     && escape ~move_mode:false {js| |js} = (false, "")
     && escape ~move_mode:true "   " = (false, "")
     && escape ~move_mode:false "query" = (true, ""))

let test_cmdk_move_shift_return () =
  let module C = Cmdk_state in
  let selected = [ "first"; "second" ] in
  let applied = ref [] in
  let move_op = Wire.String "move-selected-blocks" in
  let services =
    { (Cmdk_host.services ()) with
      editor_ready = (fun () -> true);
      selected_uuids = (fun () -> selected);
      editing_uuid = (fun () -> None);
      clear_selection = (fun () -> ());
      matches_shortcut = (fun _ _ -> false);
      move_blocks_bottom_op = (fun uuids target ->
        check "move uses both selected blocks in order and the highlighted destination"
          (uuids = selected && target = "destination");
        move_op);
      apply_ops = (fun ops -> applied := ops; Ui_task.resolve ()) } in
  let st = C.make ~register:false (Signal.scheduler ()) services in
  C.set st
    { C.initial_view with open_ = true; move_mode = true;
      groups = [ cmdk_group C.G_nodes
        [ cmdk_item ~act:(C.Open_page "destination") "Destination" ] ] };
  let answer = Cmdk_view.handle_keydown st
      { key = "Enter"; shift = true; meta = false; ctrl = false;
        alt = false; composing = false; query_text_selected = false } in
  check "Move blocks to uses Shift+Return to move the selection"
    (answer.prevent && answer.stop && !applied = [ move_op ]
     && not (C.get st).open_)

(* ---- Model.indent_blocks / outdent_blocks ---- *)

let uus bs =
  List.map
    (fun (b : Model.block) -> Option.value b.Model.block_uuid ~default:"?")
    bs

let test_model_delete () =
  let first = block "first" "first" in
  let child_tail = [block "keep" "keep"] in
  let parent = {(block "parent" "parent") with
    Model.block_children = block "remove" "" :: child_tail} in
  let tail = [block "tail" "tail"] in
  let p = page (first :: parent :: tail) in
  check "Backspace recognizes adjacent children without changing the page"
    (Option.is_some (Model.block_followed_by p ~before:"keep" "remove"));
  check "Backspace checks adjacency within one sibling list"
    (Model.block_followed_by p ~before:"tail" "remove" = None
     && Model.block_followed_by p ~before:"keep" "missing" = None);
  check "Delete must not cross a sibling boundary"
    (Model.delete_block ~before:"tail" p "remove" = None);
  check "Delete must report a missing row"
    (Model.delete_block p "missing" = None);
  let result = Option.get (Model.delete_block ~before:"keep" p "remove") in
  check "Deleting a child must retain other block records and the untouched tails"
    (match result.Model.page_blocks with
     | a :: parent :: rest -> a == first && parent.Model.block_children == child_tail && rest == tail
     | _ -> false)

let test_model_indent () =
  let p = page [ block "a" "A"; block "b" "B"; block "c" "C" ] in
  (* contiguous run absorbed by previous unselected sibling *)
  (match Model.indent_blocks p [ "b"; "c" ] with
   | Some p' -> (
       check "indent run: top reduced"
         (uus p'.Model.page_blocks = [ "a" ]);
       match p'.Model.page_blocks with
       | [ a ] ->
           check "indent run: children appended"
             (uus a.Model.block_children = [ "b"; "c" ])
       | _ -> check "indent run: children appended" false)
   | None -> check "indent run" false);
  (* first child has no previous sibling *)
  check "indent first child no-op"
    (Model.indent_blocks p [ "a" ] = None);
  (* non-contiguous: c joins previous unselected sibling b; a stays *)
  (match Model.indent_blocks p [ "a"; "c" ] with
   | Some p' -> (
       check "indent non-contig tops"
         (uus p'.Model.page_blocks = [ "a"; "b" ]);
       match p'.Model.page_blocks with
       | [ _; b ] ->
           check "indent non-contig: c under b"
             (uus b.Model.block_children = [ "c" ])
       | _ -> check "indent non-contig: c under b" false)
   | None -> check "indent non-contig" false);
  (* duplicate uuids = single *)
  (match
     (Model.indent_blocks p [ "b"; "b" ], Model.indent_blocks p [ "b" ])
   with
   | Some x, Some y -> check "indent dup = single" (x = y)
   | _ -> check "indent dup = single" false);
  check "indent unknown no-op" (Model.indent_blocks p [ "zz" ] = None);
  (* linked/embed rows are not indent targets *)
  let pl =
    page
      [ { (block "e" "E") with Model.block_link = Some 7 }
      ; block "b" "B" ]
  in
  check "indent link row not target"
    (Model.indent_blocks pl [ "b" ] = None);
  (* a link row further up doesn't block a later absorb *)
  let pl2 =
    page
      [ { (block "e" "E") with Model.block_link = Some 7 }
      ; block "b" "B"; block "c" "C" ]
  in
  (* a run headed by b cannot absorb into a link row above, so the
     whole indent is refused *)
  check "indent past link refused"
    (Model.indent_blocks pl2 [ "b"; "c" ] = None);
  (* selecting only c still indents it under b *)
  (match Model.indent_blocks pl2 [ "c" ] with
   | Some p' -> (
       match p'.Model.page_blocks with
       | [ _e; b' ] ->
           check "indent past link: c under b"
             (uus b'.Model.block_children = [ "c" ])
       | _ -> check "indent past link: c under b" false)
   | None -> check "indent past link: c under b" false);
  (* Indent once, after the previous sibling's existing children. *)
  let x = block ~children:[ block "z" "Z" ] "x" "X" in
  let pn =
    page
      [ block ~children:[ x; block "y" "Y" ] "p" "P" ]
  in
  (match Model.indent_blocks pn [ "y" ] with
   | Some p' -> (
       match p'.Model.page_blocks with
       | [ pr ] -> (
           match pr.Model.block_children with
           | [ x ] ->
               check "indent nested: y under x"
                 (uus x.Model.block_children = [ "z"; "y" ])
           | _ -> check "indent nested: y under x" false)
       | _ -> check "indent nested" false)
   | None -> check "indent nested" false);
  (* parent block indents under previous top-level sibling, taking its
     children along *)
  let pm =
    page
      [ block "a" "A"
      ; block ~children:[ block "x" "X"; block "y" "Y" ] "p" "P" ]
  in
  (match Model.indent_blocks pm [ "p" ] with
   | Some p' -> (
       match p'.Model.page_blocks with
       | [ a' ] -> (
           match a'.Model.block_children with
           | [ pr ] ->
               check "indent parent keeps children"
                 (uus pr.Model.block_children = [ "x"; "y" ])
           | _ -> check "indent parent keeps children" false)
       | _ -> check "indent parent" false)
   | None -> check "indent parent" false);
  (* uuid-less blocks still absorb a selected next sibling *)
  let pu =
    page
      [ { (block "x" "X") with Model.block_uuid = None }
      ; block "b" "B" ]
  in
  (match Model.indent_blocks pu [ "b" ] with
   | Some p' -> (
       match p'.Model.page_blocks with
       | [ x ] ->
           check "indent under uuid-less" (uus x.Model.block_children = [ "b" ])
       | _ -> check "indent under uuid-less" false)
   | None -> check "indent under uuid-less" false)

let test_model_outdent () =
  let pb =
    block ~children:[ block "a" "A"; block "b" "B"; block "c" "C" ] "p" "P"
  in
  let p = page [ pb ] in
  (* middle child outdents; its right siblings move under it *)
  (match Model.outdent_blocks ~logical:false p [ "b" ] with
   | Some p' -> (
       check "outdent mid: order" (uus p'.Model.page_blocks = [ "p"; "b" ]);
       match p'.Model.page_blocks with
       | [ pr; b' ] ->
           check "outdent mid: prefix stays"
             (uus pr.Model.block_children = [ "a" ]);
           check "outdent mid: suffix under selected"
             (uus b'.Model.block_children = [ "c" ])
       | _ -> check "outdent mid" false)
   | None -> check "outdent mid" false);
  (* Logical mode lifts the run without adopting following siblings. *)
  (match Model.outdent_blocks ~logical:true p [ "a"; "b" ] with
   | Some { Model.page_blocks = [ pr; a'; b' ]; _ } ->
       check "logical outdent retains later siblings under parent"
         (uus pr.Model.block_children = [ "c" ]
          && a'.Model.block_children = [] && b'.Model.block_children = [])
   | _ -> check "logical outdent shape" false);
  (* contiguous run at tail: no suffix *)
  (match Model.outdent_blocks ~logical:false p [ "b"; "c" ] with
   | Some p' -> (
       match p'.Model.page_blocks with
       | [ pr; b'; c' ] ->
           check "outdent tail run"
             (uus p'.Model.page_blocks = [ "p"; "b"; "c" ]
             && uus pr.Model.block_children = [ "a" ]
             && b'.Model.block_children = []
             && c'.Model.block_children = [])
       | _ -> check "outdent tail run" false)
   | None -> check "outdent tail run" false);
  (* head run: empty prefix, suffix under last selected *)
  (match Model.outdent_blocks ~logical:false p [ "a"; "b" ] with
   | Some p' -> (
       match p'.Model.page_blocks with
       | [ pr; _; b' ] ->
           check "outdent head: empty prefix" (pr.Model.block_children = []);
           check "outdent head: suffix under last"
             (uus b'.Model.block_children = [ "c" ])
       | _ -> check "outdent head" false)
   | None -> check "outdent head" false);
  (* non-contiguous: only the first selected run outdents; later
     selected blocks land inside it as children *)
  (match Model.outdent_blocks ~logical:false p [ "a"; "c" ] with
   | Some p' -> (
       match p'.Model.page_blocks with
       | [ _; a' ] ->
           check "outdent non-contig: c under a"
             (uus a'.Model.block_children = [ "b"; "c" ])
       | _ -> check "outdent non-contig" false)
   | None -> check "outdent non-contig" false);
  check "outdent top-level no-op" (Model.outdent_blocks ~logical:false p [ "p" ] = None);
  check "outdent unknown no-op" (Model.outdent_blocks ~logical:false p [ "z" ] = None);
  (* selected block keeps own children; suffix appended after them *)
  let pb2 =
    block
      ~children:
        [ { (block "b" "B") with
            Model.block_children = [ block "g" "G" ] }
        ; block "x" "X" ]
      "p" "P"
  in
  (match Model.outdent_blocks ~logical:false (page [ pb2 ]) [ "b" ] with
   | Some p' -> (
       match p'.Model.page_blocks with
       | [ _; b' ] ->
           check "outdent keeps children, suffix appended"
             (uus b'.Model.block_children = [ "g"; "x" ])
       | _ -> check "outdent keeps children" false)
   | None -> check "outdent keeps children" false);
  (match Model.outdent_blocks ~logical:true (page [ pb2 ]) [ "b" ] with
   | Some { Model.page_blocks = [ pr; b' ]; _ } ->
       check "logical outdent preserves both existing subtrees"
         (uus pr.Model.block_children = [ "x" ]
          && uus b'.Model.block_children = [ "g" ])
   | _ -> check "logical outdent subtrees" false);
  (* several parents in one pass *)
  let p2 =
    page
      [ block ~children:[ block "a" "A"; block "b" "B" ] "p1" "P1"
      ; block ~children:[ block "c" "C"; block "d" "D" ] "p2" "P2" ]
  in
  (match Model.outdent_blocks ~logical:false p2 [ "b"; "d" ] with
   | Some p' ->
       check "outdent multi-parent"
         (uus p'.Model.page_blocks = [ "p1"; "b"; "p2"; "d" ])
   | None -> check "outdent multi-parent" false);
  (* deeper nesting *)
  let pd =
    page
      [ block
          ~children:[ block ~children:[ block "x" "X"; block "y" "Y" ] "m" "M" ]
          "p" "P" ]
  in
  (match Model.outdent_blocks ~logical:false pd [ "y" ] with
   | Some p' -> (
       match p'.Model.page_blocks with
       | [ pr ] -> (
           match pr.Model.block_children with
           | [ m'; yr ] ->
               check "outdent deep"
                 (uus m'.Model.block_children = [ "x" ]
                 && yr.Model.block_uuid = Some "y")
           | _ -> check "outdent deep" false)
       | _ -> check "outdent deep" false)
   | None -> check "outdent deep" false)

(* ---- sdk_convert ---- *)

external undefined_json : Js.Json.t = "undefined"

let json_get o k =
  match Js.Json.decodeObject o with
  | Some d -> Js.Dict.get d k
  | None -> None

let json_str o k = Option.bind (json_get o k) Js.Json.decodeString

let test_sdk_convert () =
  eqs "camel basic" "journalDay" (Sdk_convert.camel_case "journal-day");
  eqs "camel snake" "aBC" (Sdk_convert.camel_case "a_b-c");
  eqs "camel trailing dash" "x" (Sdk_convert.camel_case "x-");
  eqs "camel untouched" "foo" (Sdk_convert.camel_case "foo");
  check "split_ns qualified"
    (Sdk_convert.split_ns "a/b" = (Some "a", "b"));
  check "split_ns unqualified"
    (Sdk_convert.split_ns "abc" = (None, "abc"));
  check "split_ns multi-slash"
    (Sdk_convert.split_ns "a/b/c" = (Some "a", "b/c"));
  eqs "json name kept ns" ":logseq.property/foo"
    (Sdk_convert.json_name_of_keyword "logseq.property/foo");
  eqs "json name block ns" "journalDay"
    (Sdk_convert.json_name_of_keyword "block/journal-day");
  eqs "json name unqualified" "someKey"
    (Sdk_convert.json_name_of_keyword "some-key");
  eqs "json name camel off" "journal-day"
    (Sdk_convert.json_name_of_keyword ~camel:false "block/journal-day");
  check "hidden tx-id" (Sdk_convert.hidden_key (Wire.kw "block/tx-id"));
  check "hidden block.temp"
    (Sdk_convert.hidden_key (Wire.kw "block.temp/x"));
  check "hidden normal" (not (Sdk_convert.hidden_key (Wire.kw "block/title")));
  check "hidden string key"
    (not (Sdk_convert.hidden_key (Wire.String "block.temp/x")));
  eqs "map key kw" "journalDay"
    (Sdk_convert.map_key_json (Wire.kw "block/journal-day"));
  eqs "map key str" "x" (Sdk_convert.map_key_json (Wire.String "x"));
  (* json_of_wire: hidden keys stripped, uuid+title maps get
     content/fullTitle aliases, kept-ns keywords keep ':', sets->arrays *)
  let j =
    Sdk_json.to_js (Sdk_convert.json_of_wire
      (wmap
         [ "block/uuid", Wire.Uuid "u1"
         ; "block/title", Wire.String "T"
         ; "block/tx-id", Wire.Int 9
         ; "logseq.property/kind", Wire.Keyword "logseq.property.type/number"
         ; "block.temp/x", Wire.String "tmp" ]))
  in
  eqs "json uuid" "u1" (Option.value (json_str j "uuid") ~default:"-");
  eqs "json content alias" "T"
    (Option.value (json_str j "content") ~default:"-");
  eqs "json fullTitle alias" "T"
    (Option.value (json_str j "fullTitle") ~default:"-");
  check "json hidden stripped" (json_get j "txId" = None);
  eqs "json kept-ns kw value" ":logseq.property.type/number"
    (Option.value (json_str j ":logseq.property/kind") ~default:"-");
  (match
     json_get
       (Sdk_json.to_js (Sdk_convert.json_of_wire
          (wmap [ "s", Wire.Set [ Wire.Int 1; Wire.Int 2 ] ])))
       "s"
   with
   | Some a -> (
       match Js.Json.decodeArray a with
       | Some arr -> check "json set->array" (Array.length arr = 2)
       | None -> check "json set->array" false)
   | None -> check "json set->array" false);
  (* wire_of_json *)
  check "wire undefined" (Sdk_convert.wire_of_json (Sdk_json.of_js undefined_json) = Wire.Nil);
  check "wire int" (Sdk_convert.wire_of_json (Sdk_json.of_js (Js.Json.number 3.0)) = Wire.Int 3);
  check "wire float"
    (Sdk_convert.wire_of_json (Sdk_json.of_js (Js.Json.number 1.5)) = Wire.Float 1.5);
  check "wire bool"
    (Sdk_convert.wire_of_json (Sdk_json.of_js (Js.Json.boolean true)) = Wire.Bool true);
  check "wire null" (Sdk_convert.wire_of_json (Sdk_json.of_js Js.Json.null) = Wire.Nil);
  check "wire string"
    (Sdk_convert.wire_of_json (Sdk_json.of_js (Js.Json.string "s")) = Wire.String "s");
  check "wire obj string keys"
    (Sdk_convert.wire_of_json
       (Sdk_json.of_js
          (Js.Json.object_ (Js.Dict.fromList [ "k", Js.Json.number 1.0 ])))
     = Wire.Map [ (Wire.String "k", Wire.Int 1) ]);
  check "wire array"
    (Sdk_convert.wire_of_json (Sdk_json.of_js (Js.Json.array [| Js.Json.number 1.0 |]))
     = Wire.Array [ Wire.Int 1 ]);
  (* key_reduces *)
  check "reduces block/tags" (Sdk_convert.key_reduces (Wire.kw "block/tags"));
  check "reduces block/title"
    (not (Sdk_convert.key_reduces (Wire.kw "block/title")));
  check "reduces db ns" (not (Sdk_convert.key_reduces (Wire.kw "db/ident")));
  check "reduces custom ns" (Sdk_convert.key_reduces (Wire.kw "custom/prop"));
  check "reduces unqualified" (Sdk_convert.key_reduces (Wire.kw "tags"));
  check "reduces never string"
    (not (Sdk_convert.key_reduces (Wire.String "block/tags")));
  (* ref_ids *)
  let ent = wmap [ "db/id", Wire.Int 42; "block/title", Wire.String "t" ] in
  check "ref_ids collapse"
    (Sdk_convert.ref_ids ent = Wire.Int 42);
  check "ref_ids int64"
    (Sdk_convert.ref_ids (wmap [ "db/id", Wire.Int64 9L ]) = Wire.Int 9);
  check "ref_ids no id recurses"
    (Sdk_convert.ref_ids (wmap [ "x", wmap [ "db/id", Wire.Int 2 ] ])
     = wmap [ "x", Wire.Int 2 ]);
  (* property_refs_to_ids: only ref keys collapse *)
  check "refs->ids under block/tags"
    (Sdk_convert.property_refs_to_ids
       (wmap [ "block/tags", Wire.List [ ent ] ])
     = wmap [ "block/tags", Wire.List [ Wire.Int 42 ] ]);
  check "refs->ids keeps block/title"
    (Sdk_convert.property_refs_to_ids (wmap [ "block/title", ent ])
     = wmap [ "block/title", ent ]);
  check "refs->ids custom key"
    (Sdk_convert.property_refs_to_ids (wmap [ "custom/ref", ent ])
     = wmap [ "custom/ref", Wire.Int 42 ])

(* ---- sdk_util ---- *)

let test_sdk_util () =
  check "uuid ok"
    (Wire.is_uuid_string "123e4567-e89b-42d3-a456-426614174000");
  check "uuid bad len" (not (Wire.is_uuid_string "123e4567"));
  check "uuid bad dash pos"
    (not
       (Wire.is_uuid_string "123e4567e89b-42d3-a456-426614174000"));
  check "uuid non-hex head"
    (not
       (Wire.is_uuid_string "zzze4567-e89b-42d3-a456-426614174000"));
  (* only the first 8 chars are hex-checked — pin the quirk *)
  check "uuid lax tail"
    (Wire.is_uuid_string "123e4567-xxxx-xxxx-xxxx-xxxxxxxxxxxx");
  eqs "trim_leading mixed" "x" (Sdk_util.trim_leading ":_ \t\nx");
  eqs "trim_leading all" "" (Sdk_util.trim_leading ":_ :_");
  eqs "trim_leading none" "abc" (Sdk_util.trim_leading "abc");
  check "ident_char"
    (Sdk_util.ident_char_ok 'a' && Sdk_util.ident_char_ok '?'
    && not (Sdk_util.ident_char_ok ' '));
  eqs "normalize digit" "NUM-3abc" (Sdk_util.normalize_ident_name "3abc");
  eqs "normalize filters" "ab?c" (Sdk_util.normalize_ident_name "a b?c");
  eqs "property_title" "foo" (Sdk_util.property_title " : foo ");
  eqs "sanitize prop" "myprop" (Sdk_util.sanitize_property_name " my prop ");
  eqs "ident qualified" "ns/x" (Sdk_util.property_ident "ns/x");
  eqs "ident unqualified" "plugin.property._test_plugin/foo"
    (Sdk_util.property_ident "foo");
  eqs "ident digit" "plugin.property._test_plugin/NUM-3x"
    (Sdk_util.property_ident "3x");
  check "wire_elems array"
    (Wire.elems (Wire.Array [ Wire.Int 1 ]) = [ Wire.Int 1 ]);
  check "wire_elems map" (Wire.elems (Wire.Map []) = []);
  eqs "sanity lc" "foo" (Sdk_util.page_name_sanity_lc "Foo");
  eqs "sanity boundary slashes" "foo"
    (Sdk_util.page_name_sanity_lc "/Foo/");
  eqs "sanity ns child" "ns/child" (Sdk_util.page_name_sanity_lc "/ns/child");
  eqi "find_from hit" 2 (Sdk_util.find_from "aabb" 0 "b");
  eqi "find_from miss" (-1) (Sdk_util.find_from "aa" 0 "b");
  eqi "find_from offset" 1 (Sdk_util.find_from "abab" 1 "b");
  eqi "find_from offset 2" 3 (Sdk_util.find_from "abab" 2 "b");
  check "page_ref_names basic"
    (Sdk_util.page_ref_names "see [[Some Page]]" = [ "Some Page" ]);
  check "page_ref_names uuid skipped"
    (Sdk_util.page_ref_names "[[123e4567-e89b-42d3-a456-426614174000]]" = []);
  check "page_ref_names dedup"
    (Sdk_util.page_ref_names "[[x]] and [[x]]" = [ "x" ]);
  check "page_ref_names unclosed" (Sdk_util.page_ref_names "[[open" = []);
  check "page_ref_names empty" (Sdk_util.page_ref_names "[[]]" = []);
  eqs "replace_all" "xbx" (Sdk_util.replace_all "xax" ~pat:"a" ~rep:"b");
  eqs "replace_all empty pat" "ab"
    (Sdk_util.replace_all "ab" ~pat:"" ~rep:"x");
  check "collect_title_strings nested"
    (List.sort compare
       (Sdk_util.collect_title_strings
          (wmap
             [ "block/title", Wire.String "t1"
             ; "x", Wire.List [ wmap [ "block/title", Wire.String "t2" ] ] ])
          [])
     = [ "t1"; "t2" ]);
  eqs "edn_escape" "a\\\\b\\\"c" (Sdk_util.edn_escape "a\\b\"c");
  check "hashtag start" (Sdk_util.hashtag_names "#tag text" = [ "tag" ]);
  check "hashtag after space" (Sdk_util.hashtag_names "a #tag" = [ "tag" ]);
  check "hashtag mid-word skipped" (Sdk_util.hashtag_names "a#tag" = []);
  check "hashtag digit skipped" (Sdk_util.hashtag_names "#1tag" = []);
  check "hashtag bracket skipped" (Sdk_util.hashtag_names "#[[x]]" = []);
  check "hashtag tag chars" (Sdk_util.hashtag_names "#a-b.c_d" = [ "a-b.c_d" ]);
  check "hashtag after paren" (Sdk_util.hashtag_names "(#tag)" = [ "tag" ]);
  check "hashtag dedup" (Sdk_util.hashtag_names "#t #t" = [ "t" ]);
  (* rewrite_title_refs: [[name]] -> [[uuid]], stub appended to
     block/refs; only class-resolved hashtags also land in block/tags *)
  let out =
    Sdk_util.rewrite_title_refs ~tags:[] [ ("x", "u-x") ]
      (wmap
         [ "block/title", Wire.String "see [[X]]"
         ; "block/refs", Wire.List [ wmap [ "block/uuid", Wire.Uuid "old" ] ] ])
  in
  eqs "rewrite title" "see [[u-x]]"
    (Option.value (Wire.map_get_string out "block/title") ~default:"");
  (match Wire.get out "block/refs" with
   | Some (Wire.List [ _old; stub ]) ->
       check "rewrite ref stub"
         (Wire.map_get_string stub "block/title" = Some "X"
         && Wire.map_get_uuid stub "block/uuid" = Some "u-x"
         && Wire.map_get_string stub "block/name" = Some "x"
         && Wire.map_get_string stub "block/type" = Some "page")
   | _ -> check "rewrite ref stub" false);
  let out2 =
    Sdk_util.rewrite_title_refs ~tags:[ "cls" ]
      [ ("cls", "u-cls"); ("misc", "u-misc") ]
      (wmap
         [ "block/title", Wire.String "a #cls and #misc"
         ; "block/tags", Wire.List [] ])
  in
  (match Wire.get out2 "block/tags" with
   | Some (Wire.List [ tag ]) ->
       check "rewrite class tag stub"
         (Wire.map_get_uuid tag "block/uuid" = Some "u-cls"
         && Wire.get tag "block/type" = None)
   | _ -> check "rewrite class tag stub" false);
  (match Wire.get out2 "block/refs" with
   | Some (Wire.List xs) ->
       check "rewrite hashtags both become refs" (List.length xs = 2)
   | _ -> check "rewrite hashtags both become refs" false);
  (* non-class hashtag: no block/tags key added *)
  let out3 =
    Sdk_util.rewrite_title_refs ~tags:[] [ ("misc", "u-misc") ]
      (wmap [ "block/title", Wire.String "a #misc" ])
  in
  check "rewrite non-class tag: no tags key"
    (Wire.get out3 "block/tags" = None);
  (* already-id refs untouched *)
  let idtitle = "[[123e4567-e89b-42d3-a456-426614174000]]" in
  check "rewrite id refs untouched"
    (Sdk_util.rewrite_title_refs ~tags:[] []
       (wmap [ "block/title", Wire.String idtitle ])
     = wmap [ "block/title", Wire.String idtitle ]);
  (* nested maps recurse *)
  (match
     Wire.get
       (Sdk_util.rewrite_title_refs ~tags:[] [ ("p", "u-p") ]
          (wmap
             [ "nested", wmap [ "block/title", Wire.String "[[P]]" ] ]))
       "nested"
   with
   | Some m ->
       eqs "rewrite nested" "[[u-p]]"
         (Option.value (Wire.map_get_string m "block/title") ~default:"")
   | None -> check "rewrite nested" false);
  (* block_of_pair *)
  check "block_of_pair key"
    (Wire.block_of_pair
       (Wire.Map [ (Wire.String "block", Wire.Int 5) ])
     = Some (Wire.Int 5));
  check "block_of_pair seq"
    (Wire.block_of_pair
       (Wire.Array [ Wire.Int 1; Wire.String "b" ])
     = Some (Wire.String "b"));
  check "block_of_pair none" (Wire.block_of_pair (Wire.Int 1) = None);
  (* eid_wire_of_json *)
  check "eid number"
    (Sdk_util.eid_wire_of_json (Js.Json.number 5.0) = Some (Wire.Int64 5L));
  check "eid string"
    (Sdk_util.eid_wire_of_json (Js.Json.string "s") = Some (Wire.String "s"));
  check "eid {id}"
    (Sdk_util.eid_wire_of_json
       (Js.Json.object_ (Js.Dict.fromList [ "id", Js.Json.number 3.0 ]))
     = Some (Wire.Int64 3L));
  check "eid {uuid}"
    (Sdk_util.eid_wire_of_json
       (Js.Json.object_ (Js.Dict.fromList [ "uuid", Js.Json.string "u" ]))
     = Some (Wire.String "u"));
  check "eid null" (Sdk_util.eid_wire_of_json Js.Json.null = None);
  (* is_class_entity *)
  check "class entity"
    (Sdk_util.is_class_entity
       (wmap
          [ "block/tags"
          , Wire.Set
              [ wmap [ "db/ident", Wire.Keyword "logseq.class/Tag" ] ] ]));
  check "non-class entity"
    (not
       (Sdk_util.is_class_entity
          (wmap
             [ "block/tags"
             , Wire.Set
                 [ wmap [ "db/ident", Wire.Keyword "logseq.class/Page" ] ]
             ])));
  check "block_uuid_of"
    (Sdk_util.block_uuid_of (wmap [ "block/uuid", Wire.Uuid "uu" ])
     = Some "uu");
  (* arg helpers *)
  check "arg_is_nil null" (Sdk_util.arg_is_nil Js.Json.null);
  check "arg_is_nil undefined" (Sdk_util.arg_is_nil undefined_json);
  check "arg_is_nil val" (not (Sdk_util.arg_is_nil (Js.Json.number 0.0)));
  check "arg_string" (Sdk_util.arg_string (Js.Json.string "x") = Some "x");
  check "arg_string nil" (Sdk_util.arg_string Js.Json.null = None);
  check "arg_map nil" (Sdk_util.arg_map Js.Json.null = Wire.Map [])

(* ---- views_builder ---- *)

let barg dsl disp = { Views_builder.a_dsl = dsl; a_disp = disp }
let ci f args = Views_builder.CItem (f, args)

let test_views_builder () =
  let open Views_builder in
  (* to_dsl / tree_to_dsl *)
  let task = CItem ("task", [ barg "\"TODO\"" "TODO" ]) in
  eqs "to_dsl op" "(and (task \"TODO\"))" (to_dsl (COp ("and", [ task ])));
  eqs "to_dsl page-ref" "[[b]]" (to_dsl (CItem ("page-ref", [ barg "[[b]]" "b" ])));
  eqs "to_dsl no args" "(f)" (to_dsl (CItem ("f", [])));
  eqs "to_dsl text" "\"hi\"" (to_dsl (CText "hi"));
  eqs "tree_to_dsl collapse" "(task \"TODO\")" (tree_to_dsl (COp ("and", [ task ])));
  eqs "tree_to_dsl empty" "" (tree_to_dsl (COp ("and", [])));
  let mixed = COp ("and", [ COp ("or", [ task ]); CText "Gamma" ]) in
  check "Reopened mixed query keeps the single-clause OR insertion scope"
    (tree_of_src (tree_to_dsl mixed) = mixed);
  (* unwrap / strip_ref *)
  eqs "unwrap quoted" "x" (unwrap "\"x\"");
  eqs "unwrap bare" "x" (unwrap "x");
  eqs "unwrap single quote" "\"" (unwrap "\"");
  eqs "strip_ref" "x" (strip_ref "[[x]]");
  eqs "strip_ref short" "[[" (strip_ref "[[");
  eqs "strip_ref plain" "x" (strip_ref "x");
  (* arg_of_wire *)
  check "arg page-ref"
    (arg_of_wire (Wire.Array [ Wire.Array [ Wire.String "p" ] ])
     = barg "[[p]]" "p");
  check "arg string" (arg_of_wire (Wire.String "s") = barg "\"s\"" "s");
  check "arg keyword" (arg_of_wire (Wire.Keyword "k") = barg ":k" "k");
  check "arg int" (arg_of_wire (Wire.Int 3) = barg "3" "3");
  (* clause_of_wire *)
  check "clause op rejects unsupported children instead of dropping them"
    (clause_of_wire (Wire.List [ Wire.Symbol "and"; Wire.Symbol "x" ]) = None);
  (match
     clause_of_wire
       (Wire.List [ Wire.Symbol "property"; Wire.Keyword "k" ])
   with
   | Some (CItem ("property", [ a ])) ->
       check "clause item arg" (a.a_dsl = ":k")
   | _ -> check "clause item arg" false);
  check "clause text" (clause_of_wire (Wire.String "q") = Some (CText "q"));
  (match
     clause_of_wire (Wire.Array [ Wire.Array [ Wire.String "p" ] ])
   with
   | Some (CItem ("page-ref", _)) -> check "clause page-ref" true
   | _ -> check "clause page-ref" false);
  check "clause non-form" (clause_of_wire (Wire.Int 1) = None);
  (* tree_of_src *)
  (match tree_of_src "(and (property :x))" with
   | COp ("and", [ CItem ("property", _) ]) -> check "tree_of_src op" true
   | _ -> check "tree_of_src op" false);
  (match tree_of_src "\"text\"" with
   | COp ("and", [ CText "text" ]) -> check "tree_of_src text wrap" true
   | _ -> check "tree_of_src text wrap" false);
  check "tree_of_src treats bare symbols as full-text searches"
    (tree_of_src "sym" = COp ("and", [CText "sym"]));
  check "tree_of_src treats unwrapped clauses as full-text searches"
    (tree_of_src "(broken" = COp ("and", [CText "(broken"]));
  check "tree_of_src preserves malformed wrapped DSL"
    (tree_of_src "(and (property :x)" = CInvalid "(and (property :x)");
  check "tree_of_src retains the complete plain-text query"
    (tree_of_src "Search seed parity" = COp ("and", [CText "Search seed parity"]));
  (* loc-based tree surgery: loc [i] at a group indexes clause i-1;
     [0] targets the group node itself *)
  let ta, tb, tc = (ci "a" [], ci "b" [], ci "c" []) in
  let tor = COp ("or", [ tb; tc ]) in
  let t = COp ("and", [ ta; tor ]) in
  check "get_at root" (get_at t [] = Some t && get_at t [ 0 ] = Some t);
  check "get_at child" (get_at t [ 1 ] = Some ta && get_at t [ 2 ] = Some tor);
  check "get_at nested" (get_at t [ 2; 2 ] = Some tc);
  check "get_at oob" (get_at t [ 3 ] = None);
  check "get_at into leaf" (get_at t [ 1; 1 ] = None);
  check "append_at root"
    (append_at t [ 0 ] tc = COp ("and", [ ta; tor; tc ]));
  check "append_at nested"
    (append_at t [ 2; 0 ] ta = COp ("and", [ ta; COp ("or", [ tb; tc; ta ]) ]));
  check "append_at leaf no-op" (append_at t [ 1 ] tc = t);
  check "remove_at child" (remove_at t [ 1 ] = COp ("and", [ tor ]));
  check "remove_at nested"
    (remove_at t [ 2; 1 ] = COp ("and", [ ta; COp ("or", [ tc ]) ]));
  check "remove_at root resets" (remove_at t [] = COp ("and", []));
  check "remove_at oob" (remove_at t [ 9 ] = t);
  check "replace_at root" (replace_at t [ 0 ] tc = tc);
  check "replace_at child"
    (replace_at t [ 1; 0 ] tc = COp ("and", [ tc; tor ]));
  check "replace_at nested"
    (replace_at t [ 2; 2; 0 ] ta
     = COp ("and", [ ta; COp ("or", [ tb; ta ]) ]));
  check "replace_at leaf preserves sibling branches"
    (replace_at t [ 1 ] tc = COp ("and", [ tc; tor ]));
  check "wrap_op"
    (wrap_op t [ 2; 0 ] "not"
     = COp ("and", [ ta; COp ("not", [ tor ]) ]));
  check "wrap_op oob" (wrap_op t [ 9 ] "not" = t);
  check "is_op" (is_op "and" && is_op "or" && is_op "not" && not (is_op "property"))

(* ---- views_wire ---- *)

let test_views_wire () =
  check "seq_items set"
    (Wire.elems (Wire.Set [ Wire.Int 1 ]) = [ Wire.Int 1 ]);
  check "seq_items other" (Wire.elems (Wire.Int 1) = []);
  check "as_float int" (Views_wire.as_float (Wire.Int 2) = Some 2.);
  check "as_float i64" (Views_wire.as_float (Wire.Int64 2L) = Some 2.);
  check "as_float none" (Views_wire.as_float (Wire.String "x") = None);
  check "ref_uuid map"
    (Views_wire.ref_uuid (wmap [ "block/uuid", Wire.Uuid "u" ]) = Some "u");
  check "ref_uuid bare" (Views_wire.ref_uuid (Wire.Uuid "u") = Some "u");
  check "ref_uuid int" (Views_wire.ref_uuid (Wire.Int 3) = None);
  check "ref_title"
    (Views_wire.ref_title (wmap [ "block/title", Wire.String "t" ])
     = Some "t");
  check "ref_id" (Views_wire.ref_id (wmap [ "db/id", Wire.Int 4 ]) = Some 4);
  let rk = Wire.Keyword "rq1" in
  let snap =
    wmap
      [ "slots"
      , Wire.Map
          [ ( Wire.Array [ Wire.Keyword "resource"; rk ]
            , wmap [ "value", Wire.Int 7 ] )
          ; ( Wire.Array [ Wire.Keyword "resource"; Wire.Keyword "other" ]
            , wmap [ "value", Wire.Int 9 ] ) ] ]
  in
  check "slot value" (Views_wire.snapshot_slot_value snap rk = Some (Wire.Int 7));
  check "slot miss"
    (Views_wire.snapshot_slot_value snap (Wire.Keyword "zzz") = None);
  check "slot no slots"
    (Views_wire.snapshot_slot_value (Wire.Map []) rk = None);
  check "ident kw" (Views_wire.ident_of_value (Wire.Keyword "k/v") = Some "k/v");
  check "ident map"
    (Views_wire.ident_of_value (wmap [ "db/ident", Wire.Keyword "k/v" ])
     = Some "k/v");
  check "ident none" (Views_wire.ident_of_value (Wire.Int 1) = None);
  check "str_list"
    (Views_wire.str_list
       (Wire.List [ Wire.String "a"; Wire.Keyword "b"; Wire.Int 1 ])
     = [ "a"; "b" ]);
  (* decode_view_ent *)
  let ent =
    wmap
      [ "block/uuid", Wire.Uuid "vu"
      ; "db/id", Wire.Int 5
      ; "block/title", Wire.String "V"
      ; ( "logseq.property.view/type"
        , wmap [ "db/ident", Wire.Keyword "logseq.property.view/type.list" ] )
      ; ( "logseq.property.table/hidden-columns"
        , Wire.List [ Wire.Keyword "block/title" ] )
      ; "logseq.property.view/group-by-property", Wire.Keyword "p/g"
      ; "logseq.property.view/sort-groups-desc?", Wire.Bool true ]
  in
  (match Views_wire.decode_view_ent ent with
   | Some v ->
       check "view ent fields"
         (v.Views_wire.vu = "vu" && v.vid = 5 && v.vtitle = "V"
         && v.vtype = "logseq.property.view/type.list"
         && v.vhidden = [ "block/title" ]
         && v.vgroup_by = Some "p/g"
         && v.vgroup_desc = Some true)
   | None -> check "view ent fields" false);
  (match
     Views_wire.decode_view_ent (wmap [ "block/uuid", Wire.Uuid "u" ])
   with
   | Some v ->
       check "view ent defaults"
         (v.Views_wire.vtype = "logseq.property.view/type.table"
         && v.vid = 0 && v.vgroup_desc = None)
   | None -> check "view ent defaults" false);
  check "view ent no uuid"
    (Views_wire.decode_view_ent (wmap [ "block/title", Wire.String "t" ])
     = None);
  (* decode_view_data *)
  (match
     Views_wire.decode_view_data
       (wmap
          [ "rows", Wire.List [ Wire.Uuid "a"; Wire.Uuid "b" ]
          ; "count", Wire.Int 2
          ; ( "row-previews"
            , Wire.Map
                [ (Wire.Uuid "a", wmap [ "block/title", Wire.String "ta" ]) ]
            )
          ; "properties"
          , Wire.List
              [ Wire.Keyword "p/x"; wmap [ "db/ident", Wire.Keyword "p/y" ] ]
          ])
   with
   | Views_wire.VFlat f ->
       check "view data flat"
         (f.rows = [ "a"; "b" ] && f.count = 2
         && f.qprops = [ "p/x"; "p/y" ]
         && Hashtbl.find_opt f.previews "a" <> None)
   | _ -> check "view data flat" false);
  (match
     Views_wire.decode_view_data
       (wmap
          [ "partition", Wire.Keyword "grouped"
          ; ( "groups"
            , Wire.List
                [ wmap
                    [ "value", wmap [ "block/title", Wire.String "g1" ]
                    ; "rows", Wire.List [ Wire.Uuid "r1" ] ] ] ) ])
   with
   | Views_wire.VGrouped [ g ] ->
       check "view data grouped"
         (g.Views_wire.grows = [ "r1" ]
         && Wire.map_get_string g.gv "block/title" = Some "g1")
   | _ -> check "view data grouped" false);
  (match
     Views_wire.decode_view_data
       (wmap
          [ "partition", Wire.Keyword "grouped-list"
          ; ( "groups"
            , Wire.List
                [ wmap
                    [ "value", Wire.Int 1
                    ; ( "partitions"
                      , Wire.List
                          [ wmap
                              [ "breadcrumb-uuid", Wire.Uuid "b1"
                              ; "rows", Wire.List [ Wire.Uuid "r1" ] ] ] )
                    ] ] ) ])
   with
   | Views_wire.VGroupedList [ g ] ->
       check "view data grouped-list"
         (g.Views_wire.glparts = [ ("b1", [ "r1" ]) ])
   | _ -> check "view data grouped-list" false);
  check "view data empty"
    (Views_wire.decode_view_data (Wire.Int 1) = Views_wire.VEmpty);
  (* reference windows keep the decoded total and mount a prefix *)
  let ent u =
    wmap [ "kind", Wire.Keyword "entity"; "uuid", Wire.Uuid u ]
  in
  let grows n prefix =
    List.init n (fun i -> prefix ^ string_of_int i)
  in
  let grouped =
    Views_wire.VGrouped
      [ { Views_wire.gv = ent "p1"; grows = grows 100 "a" }
      ; { Views_wire.gv = ent "p2"; grows = grows 20 "b" } ]
  in
  check "ref window keeps the full count" (Views_wire.row_count grouped = 120);
  (match Views_wire.slice_view_data grouped 48 with
   | Views_wire.VGrouped [ g ] ->
       check "slice keeps the first group only" (List.length g.grows = 48);
       check "slice starts at the first row" (List.hd g.grows = "a0")
   | _ -> check "slice keeps the first group only" false);
  (match Views_wire.slice_view_data grouped 0 with
   | Views_wire.VGrouped [] -> check "zero slice mounts nothing" true
   | _ -> check "zero slice mounts nothing" false);
  let w = Views_wire.row_window grouped ~start:48 ~stop:96 in
  check "next window is 48 rows" (List.length w.rows = 48);
  check "next window continues" (List.hd w.rows = "a48");
  check "next window stays on the first page" (w.headers = [ "p1" ]);
  let crossed = Views_wire.row_window grouped ~start:90 ~stop:110 in
  check "crossed window length" (List.length crossed.rows = 20);
  check "crossed window order"
    (List.hd crossed.rows = "a90" && List.nth crossed.rows 10 = "b0");
  check "crossed window includes both pages"
    (crossed.headers = [ "p1"; "p2" ]);
  let flat =
    Views_wire.VFlat
      { rows = [ "a"; "b"; "c" ]
      ; count = 10
      ; previews = Hashtbl.create 1
      ; qprops = [] }
  in
  (match Views_wire.slice_view_data flat 2 with
   | Views_wire.VFlat f ->
       check "flat slice keeps the server count"
         (f.rows = [ "a"; "b" ] && f.count = 10)
   | _ -> check "flat slice keeps the server count" false);
  (* prop_text *)
  eqs "prop_text str" "s" (Views_wire.prop_text (Wire.String "s"));
  eqs "prop_text int" "5" (Views_wire.prop_text (Wire.Int 5));
  eqs "prop_text bool" "true" (Views_wire.prop_text (Wire.Bool true));
  eqs "prop_text uuid" "u" (Views_wire.prop_text (Wire.Uuid "u"));
  eqs "prop_text kw" "k/v" (Views_wire.prop_text (Wire.Keyword "k/v"));
  eqs "prop_text map title" "T"
    (Views_wire.prop_text (wmap [ "block/title", Wire.String "T" ]));
  eqs "prop_text array" "a, 1"
    (Views_wire.prop_text (Wire.Array [ Wire.String "a"; Wire.Int 1 ]));
  eqs "prop_text nil" "" (Views_wire.prop_text Wire.Nil)

(* ---- views_db ---- *)

let test_views_db () =
  check "utf16 ascii" (Ui_unicode.utf16_units "ab" = [| 0x61; 0x62 |]);
  check "utf16 accented text" (Ui_unicode.utf16_units {js|é|js} = [| 0xE9 |]);
  check "utf16 surrogate pair"
    (Ui_unicode.utf16_units {js|😀|js} = [| 0xD83D; 0xDE00 |]);
  check "utf16 mixed"
    (Ui_unicode.utf16_units {js|aé中|js} = [| 0x61; 0xE9; 0x4E2D |]);
  let emojis count = String.concat "" (List.init count (fun _ -> {js|😀|js})) in
  check "truncate utf16 counts surrogate pairs"
    (Ui_unicode.truncate_utf16 (emojis 25) (Ui_unicode.utf16_budget 48) = emojis 24);
  eqi "hash empty" 0 (Views_db.hash_string "");
  eqi "hash known answer" 1968171120 (Views_db.hash_string "abc");
  check "hash deterministic"
    (Views_db.hash_string "abc" = Views_db.hash_string "abc");
  check "hash differs"
    (Views_db.hash_string "abc" <> Views_db.hash_string "abd");
  eqs "clamp_sub" "bc" (Views_db.clamp_sub "abc" 1);
  eqs "clamp_sub past end" "" (Views_db.clamp_sub "abc" 9);
  eqs "clamp_sub_n" "b" (Views_db.clamp_sub_n "abc" 1 2);
  eqs "clamp_sub_n clamp" "bc" (Views_db.clamp_sub_n "abc" 1 99);
  eqs "clamp_sub_n empty" "" (Views_db.clamp_sub_n "abc" 2 2);
  eqs "fill0 pad" "0042" (Views_db.fill0 "42" 4);
  eqs "fill0 long" "12345" (Views_db.fill0 "12345" 4);
  (* gen_view_uuid: deterministic uuid shape from owner+feature *)
  let u = Views_db.gen_view_uuid ~owner:"owneruuid" ~feature_type:"all-pages" in
  eqs "gen_view_uuid known answer" "00000006-8545-0681-0008-000000000000" u;
  check "gen_view_uuid deterministic"
    (u = Views_db.gen_view_uuid ~owner:"owneruuid" ~feature_type:"all-pages");
  check "gen_view_uuid differs by owner"
    (u <> Views_db.gen_view_uuid ~owner:"other" ~feature_type:"all-pages");
  check "gen_view_uuid differs by feature"
    (u <> Views_db.gen_view_uuid ~owner:"owneruuid" ~feature_type:"x")

(* ---- view tab order ---- *)

let test_view_tab_order () =
  let module V = Views_state in
  let view u = Option.get (Views_wire.decode_view_ent (wmap ["block/uuid", Wire.Uuid u])) in
  let views = List.map view ["a"; "b"; "c"; "d"] in
  let order = function
    | Some (vs, placement) -> Some (List.map (fun v -> v.Views_wire.vu) vs, placement)
    | None -> None in
  check "Moving a view to the front places its block before the first tab"
    (order (V.move_view views ~uuid:"c" ~to_index:0) = Some (["c"; "a"; "b"; "d"], V.Before "a"));
  check "Moving a view left places it after the view now on its left"
    (order (V.move_view views ~uuid:"d" ~to_index:1) = Some (["a"; "d"; "b"; "c"], V.After "a"));
  check "Moving a view right places it after the view it passed"
    (order (V.move_view views ~uuid:"a" ~to_index:2) = Some (["b"; "c"; "a"; "d"], V.After "c"));
  check "Moving a view to the end places it after the last view"
    (order (V.move_view views ~uuid:"b" ~to_index:3) = Some (["a"; "c"; "d"; "b"], V.After "d"));
  check "A view already at the index or no longer listed is not moved"
    (V.move_view views ~uuid:"b" ~to_index:1 = None
     && V.move_view views ~uuid:"gone" ~to_index:0 = None);
  check "A move index outside the strip is a programming error"
    (try ignore (V.move_view views ~uuid:"a" ~to_index:4); false
     with Invalid_argument _ -> true);
  (* three 100-wide tabs, 4 apart; the grabbed tab's leading edge decides *)
  let slots = [| (0., 0., 100., 24.); (104., 0., 100., 24.); (208., 0., 100., 24.) |] in
  let preview ~source ~delta = Tab_reorder.preview ~gap:4. ~source ~delta slots in
  let p = preview ~source:2 ~delta:(-150.) in
  check "Dragging the last tab past a neighbour's middle takes that neighbour's place"
    (p.Tab_reorder.to_index = 1 && p.offset = -150. && p.shift = 104.);
  check "Crossed tabs make room by one slot and the grabbed tab follows the pointer"
    (Tab_reorder.offset 1 (Some p) = 104. && Tab_reorder.offset 0 (Some p) = 0.
     && Tab_reorder.offset 2 (Some p) = -150. && Tab_reorder.offset 1 None = 0.);
  check "The grabbed tab is clamped to the strip"
    ((preview ~source:0 ~delta:(-80.)).offset = 0.
     && (preview ~source:0 ~delta:900.).offset = 208.
     && (preview ~source:0 ~delta:900.).to_index = 2);
  check "A short drag stays in place"
    ((preview ~source:1 ~delta:20.).to_index = 1)

(* ---- views_state codecs + query ---- *)

let test_sched = Signal.scheduler ()

let mk_view_inst feature =
  Views_state.make ~sched:test_sched
    ~kind:(Views_state.KQuery { block_uuid = "b1" })
    ~feature ~owner:Wire.Nil

(* Signal.set stages until stabilize — publish before reading V.get *)
let vget inst =
  Signal.stabilize test_sched;
  Views_state.get inst

let test_views_state () =
  let module V = Views_state in
  let flat rows = Views_wire.VFlat
    { rows; count = List.length rows; previews = Hashtbl.create 0; qprops = [] } in
  let table = { (V.empty_vstate ()) with data = flat ["a"; "b"; "c"];
    sorting = V.default_sorting } in
  let edited = V.pin_edited_row table "b" in
  let refreshed = flat ["b"; "a"; "c"] in
  let explicit = Option.get (Views_wire.decode_view_ent (wmap
    ["block/uuid", Wire.Uuid "view";
     "logseq.property.table/sorting", V.sorting_to_wire V.default_sorting])) in
  check "An edited task keeps its position through consecutive implicit sort refreshes"
    (V.reconcile_table_order edited refreshed = (table.data, Some ("b", 1)));
  check "Leaving the table, explicit sorting and grouping honor server order"
    (List.for_all (fun state -> V.reconcile_table_order state refreshed = (refreshed, None))
       [table; { edited with view_ent = Some explicit };
        { edited with group_by = Some "status" }]);
  check "An edited row removed by a filter stays removed"
    (V.reconcile_table_order edited (flat ["a"]) = (flat ["a"], None));
  let pages = mk_view_inst "all-pages" in
  let scrolled = V.pin_edited_row
    { table with view_uuid = "view"; table_offset = Some 40 } "b" in
  let context state = V.ctx_of ~state pages in
  check "All Pages pins the absolute position, including the window offset"
    (scrolled.edited_row = Some ("b", 41)
     && Wire.get (context scrolled) "pinned-row" = Some (Wire.Array [Wire.Uuid "b"; Wire.Int 41]));
  check "The same pin follows adjacent windows without moving their rows"
    (let adjacent = { scrolled with table_offset = Some 0 } in
     let other = Views_wire.VFlat
       { rows = ["x"; "y"]; count = 60; previews = Hashtbl.create 0; qprops = [] } in
     context scrolled = context adjacent
     && V.reconcile_table_order adjacent other = (other, scrolled.edited_row));
  let window rows = Views_wire.VFlat
    { rows; count = 60; previews = Hashtbl.create 0; qprops = [] } in
  check "Windowed page order is authoritative when the worker applies a tag filter"
    (let matching = window ["a"; "b"; "c"] and excluded = window ["a"; "c"; "d"] in
     V.reconcile_table_order scrolled matching = (matching, scrolled.edited_row)
     && V.reconcile_table_order scrolled excluded = (excluded, None));
  check "An explicit sort or a non-windowed table never requests a page pin"
    (Wire.get (context { scrolled with view_ent = Some explicit }) "pinned-row" = None
     && Wire.get (V.ctx_of ~state:edited (mk_view_inst "class-objects")) "pinned-row" = None);
  let s =
    [ { Views_state.s_id = "block/title"; s_asc = true }
    ; { s_id = "p/x"; s_asc = false } ]
  in
  check "sorting roundtrip"
    (Views_state.sorting_of_wire (Views_state.sorting_to_wire s) = s);
  check "sorting default asc"
    (Views_state.sorting_of_wire
       (Wire.Array [ wmap [ "id", Wire.Keyword "a/b" ] ])
     = [ { Views_state.s_id = "a/b"; s_asc = true } ]);
  check "sorting non-array" (Views_state.sorting_of_wire (Wire.Int 1) = []);
  check "sorting bad rows dropped"
    (Views_state.sorting_of_wire
       (Wire.Array [ Wire.Int 1; wmap [ "id", Wire.Keyword "a/b" ] ])
     = [ { Views_state.s_id = "a/b"; s_asc = true } ]);
  let f =
    [ { Views_state.c_prop = "p/a"; c_op = "is"
      ; c_val = Some (Wire.String "v") }
    ; { c_prop = "p/b"; c_op = "empty"; c_val = None } ]
  in
  (match
     Views_state.filters_of_wire (Views_state.filters_to_wire f true)
   with
   | clauses, or_ -> check "filters roundtrip" (clauses = f && or_));
  (match
     Views_state.filters_of_wire
       (wmap
          [ "or?", Wire.Bool true
          ; ( "filters"
            , Wire.Array
                [ Wire.Array [ Wire.Keyword "p"; Wire.Keyword "o"; Wire.Nil ]
                ; Wire.Array [ Wire.Keyword "p"; Wire.Keyword "o" ]
                ; Wire.Int 7 ] ) ])
   with
   | [ c1; c2 ], true ->
       check "filters nil + bare op"
         (c1.Views_state.c_val = None && c2.c_val = None)
   | _ -> check "filters nil + bare op" false);
  check "filters non-map" (Views_state.filters_of_wire (Wire.Int 1) = ([], false));
  check "filters no filters key keeps or"
    (Views_state.filters_of_wire (wmap [ "or?", Wire.Bool true ])
     = ([], true));
  check "scalar filter values render their property value"
    (let scalar_uuid = "scalar-value" in
     let blocks = Hashtbl.create 1 in
     Hashtbl.replace blocks scalar_uuid
       (wmap
          [ "block/uuid", Wire.Uuid scalar_uuid
          ; "logseq.property/value", Wire.Int 1 ]);
     let label_inst = mk_view_inst "class-objects" in
     Views_state.set label_inst
       { (vget label_inst) with Views_state.blocks = blocks };
     Views_head.filter_value_label label_inst
       { Views_state.c_prop = "p/n"; c_op = "is"
       ; c_val = Some (Wire.Set [ Wire.Uuid scalar_uuid ]) }
     = "1");
  (* ctx_of: query-result emits row uuids; filters land when set *)
  let inst = mk_view_inst "query-result" in
  Views_state.set inst
    { (vget inst) with
      Views_state.sorting = [ { Views_state.s_id = "p/a"; s_asc = false } ]
    ; input = "q"
    ; query_rows = [ "r1" ]
    ; filters = f
    ; filters_or = true
    };
  let vs = vget inst in
  let ctx = Views_state.ctx_of inst in
  check "ctx feature"
    (Wire.get ctx "feature-type" = Some (Wire.Keyword "query-result"));
  check "ctx sorting"
    (Wire.get ctx "sorting" = Some (Views_state.sorting_to_wire vs.sorting));
  check "ctx input" (Wire.get ctx "input" = Some (Wire.String "q"));
  check "ctx filters"
    (Wire.get ctx "filters"
     = Some (Views_state.filters_to_wire vs.filters vs.filters_or));
  check "ctx query rows"
    (Wire.get ctx "query-row-uuids"
     = Some (Wire.Array [ Wire.Uuid "r1" ]));
  check "ctx no initial-row-count for query-result"
    (Wire.get ctx "initial-row-count" = None);
  let linst = mk_view_inst "linked-references" in
  check "ctx linked-references windows the first page"
    (Wire.get (Views_state.ctx_of linst) "initial-row-count"
     = Some (Wire.Int Views_wire.ref_window));
  let uinst = mk_view_inst "unlinked-references" in
  check "ctx unlinked does not send initial-row-count"
    (Wire.get (Views_state.ctx_of uinst) "initial-row-count" = None);
  check "ctx group-by"
    (let inst2 = mk_view_inst "x" in
     Views_state.update inst2 (fun s ->
         { s with Views_state.group_by = Some "p/g" });
     Signal.stabilize test_sched;
     Wire.get (Views_state.ctx_of inst2) "group-by-property-ident"
     = Some (Wire.Keyword "p/g"))

let test_views_query () =
  let inst = Views_state.make ~sched:test_sched
      ~kind:(Views_state.KQuery {block_uuid = "property-query"})
      ~feature:"query-result" ~owner:Wire.Nil in
  Views_state.update inst (fun s ->
      {s with Views_state.query_idents = ["logseq.property/type"; "block/tags"]});
  Signal.stabilize test_sched;
  check "Query columns include the built-in Property type metadata"
    (List.exists (fun c -> c.Views_state.c_id = "logseq.property/type"
       && c.Views_state.c_name = I18n.t "property.built-in/type")
       (Views_table.build_columns inst []));
  let ordered_inst = Views_state.make ~sched:test_sched
      ~kind:(Views_state.KQuery {block_uuid = "ordered-property-query"})
      ~feature:"query-result" ~owner:Wire.Nil in
  let property ident ty order uuid =
    Wire.Map
      [ Wire.kw "db/ident", Wire.Keyword ident
      ; Wire.kw "logseq.property/type", Wire.Keyword ty
      ; Wire.kw "db/cardinality", Wire.Keyword "db.cardinality/one"
      ; Wire.kw "block/order", Wire.String order
      ; Wire.kw "block/uuid", Wire.Uuid uuid ]
  in
  let all_props = Hashtbl.create 7 in
  List.iter (fun (ident, ty, order, uuid) ->
    Hashtbl.replace all_props ident (property ident ty order uuid))
    [ "user.property/label", "node", "a2", "label-prop"
    ; "user.property/rank", "number", "a1", "rank-prop" ];
  Views_state.update ordered_inst (fun s ->
      { s with
        Views_state.query_idents =
          [ "user.property/label"; "block/page"; "user.property/rank"
          ; "block/created-at"; "block/updated-at" ]
      ; is_advanced = true
      ; all_props });
  Signal.stabilize test_sched;
  check "advanced query columns follow property order and omit entity page"
    (List.map (fun c -> c.Views_state.c_id)
       (Views_table.build_columns ordered_inst [])
     = [ "select"; "block/title"; "user.property/rank"; "user.property/label"
       ; "block/created-at"; "block/updated-at" ]);
  check "plain-text query source becomes a full-text DSL string"
    (Views_query.parse_src "Search seed parity" = Views_query.QDsl "\"Search seed parity\"");
  check "plain-text query quoting preserves literal quotes and backslashes"
    (Views_query.parse_src "find \"quoted\" \\ text"
     = Views_query.QDsl (Edn.to_string (Wire.String "find \"quoted\" \\ text")));
  List.iter (fun source ->
    check "structured DSL source is not quoted as full text"
      (Views_query.parse_src source = Views_query.QDsl source))
    ["[[Target Page]]"; "[?b :block/title ?title]"; "\"quoted text\"" ];
  check "parse blank" (Views_query.parse_src "" = Views_query.QBlank);
  check "parse (and)" (Views_query.parse_src "(and)" = Views_query.QBlank);
  (match Views_query.parse_src "(and (task \"TODO\"))" with
   | Views_query.QDsl s ->
       check "parse dsl" (s = "(and (task \"TODO\"))")
   | _ -> check "parse dsl" false);
  (match
     Views_query.parse_src "{:query [:find ?e :where [?e :block/title ?t]]}"
   with
   | Views_query.QDatalog _ -> check "parse datalog" true
   | _ -> check "parse datalog" false);
  (match Views_query.parse_src "   " with
   | Views_query.QBlank -> check "parse ws blank" true
   | _ -> check "parse ws blank" false);
  (* malformed '{...' propagates the Edn parse error — pin the contract *)
  check "parse malformed raises"
    (try
       (match Views_query.parse_src "{" with _ -> false)
     with _ -> true);
  (* spec_of *)
  let inst = mk_view_inst "query-result" in
  (match
     Views_query.spec_of (Wire.Map []) "b1" (Views_query.QDsl "(task)")
   with
   | Ok spec ->
       check "spec dsl kind"
         (Wire.get spec "kind" = Some (Wire.Keyword "dsl"));
       check "spec dsl query"
         (Wire.get spec "query" = Some (Wire.String "(task)"));
       check "spec block uuid"
         (Wire.get spec "current-block-uuid" = Some (Wire.Uuid "b1"));
       check "spec removes children"
         (Wire.get spec "remove-block-children?" = Some (Wire.Bool true))
   | Error _ -> check "spec dsl" false);
  check "spec blank error"
    (Result.is_error
       (Views_query.spec_of (Wire.Map []) "b1" Views_query.QBlank));
  (match
     Views_query.spec_of (Wire.Map []) "b1"
       (Views_query.QDatalog
          (Edn.parse
             "{:query [:find ?e :where [?e :block/title ?t]] :inputs [:today]}"))
   with
   | Ok spec ->
       check "spec datalog kind"
         (Wire.get spec "kind" = Some (Wire.Keyword "datalog"));
       check "spec datalog inputs" (Wire.get spec "inputs" <> None)
   | Error _ -> check "spec datalog" false);
  check "Datalog specs omit disabled view and result transform declarations"
    (List.for_all (fun disabled ->
       let source = Views_query.parse_src
         ("{:query [:find ?e :where [?e :block/title ?t]]"
          ^ " :view " ^ disabled ^ " :result-transform " ^ disabled ^ "}") in
       match Views_query.spec_of (Wire.Map []) "b1" source with
       | Ok spec ->
           Wire.get spec "view-edn" = None && Wire.get spec "result-transform-edn" = None
       | Error _ -> false)
       [ "nil"; "false" ]);
  check "spec datalog missing query"
    (Result.is_error
       (Views_query.spec_of (Wire.Map []) "b1"
          (Views_query.QDatalog (wmap [ "x", Wire.Int 1 ]))));
  (* current page title lands in the spec *)
  let saved_model = !model_stub and saved_cp = !Runtime.current_page in
  set_page (Some (page []));
  (* views still read the derived mirror — set both for this check *)
  Runtime.current_page := Some (page []);
  (match
     Views_query.spec_of (Wire.Map []) "b1" (Views_query.QDsl "x")
   with
   | Ok spec ->
       check "spec page title"
         (Wire.get spec "current-page-title" = Some (Wire.String "p"))
   | Error _ -> check "spec page title" false);
  model_stub := saved_model;
  Runtime.current_page := saved_cp;
  (* decode_result *)
  Views_query.decode_result inst
    (wmap [ "error", wmap [ "message", Wire.String "boom" ] ]);
  let vs1 = vget inst in
  check "decode error"
    (vs1.Views_state.query_error = Some "boom"
    && vs1.query_rows = [] && vs1.query_scalar_rows = []);
  Views_query.decode_result inst
    (wmap [ "rows", Wire.Array [ Wire.Uuid "u1"; Wire.Uuid "u2" ] ]);
  let vs2 = vget inst in
  check "decode rows"
    (vs2.query_error = None && vs2.query_rows = [ "u1"; "u2" ]
    && vs2.query_scalar_rows = []);
  Views_query.decode_result inst (Wire.Array [ Wire.Int 1; Wire.Int 2 ]);
  let vs3 = vget inst in
  check "decode scalar rows"
    (vs3.query_rows = []
    && vs3.query_scalar_rows = [ Wire.Int 1; Wire.Int 2 ]);
  let text_rows =
    [ Wire.String "Projected title"
    ; Wire.String "79dd93ca-d4c7-4adc-aac2-56c9b92ca74e" ] in
  Views_query.decode_result inst (wmap [ "rows", Wire.Array text_rows ]);
  let vs4 = vget inst in
  check "decode plain query strings as scalars even when they look like UUIDs"
    (vs4.query_rows = [] && vs4.query_scalar_rows = text_rows);
  (* mixed uuid+scalar goes to scalar rows *)
  Views_query.decode_result inst (Wire.Array [ Wire.Uuid "u1"; Wire.Int 2 ]);
  check "decode mixed -> scalars"
    ((vget inst).Views_state.query_scalar_rows <> []);
  (* query_value_block *)
  let parent =
    wmap
      [ "logseq.property/query", wmap
          [ "block/uuid", Wire.Uuid "qb"; "block/title", Wire.String "(task Todo)" ] ]
  in
  check "query source is read through the property even without descendants"
    (match Views_query.query_value_block parent with
     | Some b -> Wire.map_get_string b "block/title" = Some "(task Todo)"
     | None -> false);
  check "query value missing"
    (Views_query.query_value_block (wmap []) = None)

(* ---- views_table ---- *)

let test_views_table () =
  check "page row"
    (Views_table.is_page_row (wmap [ "block/name", Wire.String "n" ]));
  check "non-page row"
    (not (Views_table.is_page_row (wmap [ "block/title", Wire.String "t" ])));
  let prop =
    wmap
      [ "db/ident", Wire.Keyword "user/rating"
      ; "block/title", Wire.String "Rating"
      ; "logseq.property/type", wmap [ "db/ident", Wire.Keyword "logseq.property.type/number" ]
      ; "db/cardinality", Wire.Keyword "db.cardinality/many" ]
  in
  (match Views_table.column_of_property prop with
   | Some c ->
       check "column_of_property"
         (c.Views_state.c_id = "user/rating" && c.c_name = "Rating"
         && c.c_type = "logseq.property.type/number" && c.c_many)
   | None -> check "column_of_property" false);
  check "column skip hide?"
    (Views_table.column_of_property
       (wmap [ "db/ident", Wire.Keyword "logseq.property/hide?" ])
     = None);
  check "column skip map type"
    (Views_table.column_of_property
       (wmap
          [ "db/ident", Wire.Keyword "p/m"
          ; "logseq.property/type", Wire.Keyword "map" ])
     = None);
  (* a qualified type ident does not match the bare "map"/"entity"
     skip names, so the column is kept *)
  check "column qualified type kept"
    (Views_table.column_of_property
       (wmap
          [ "db/ident", Wire.Keyword "p/m"
          ; "logseq.property/type"
          , Wire.Keyword "logseq.property.type/map" ])
     <> None);
  check "column no ident"
    (Views_table.column_of_property (wmap [ "block/title", Wire.String "t" ])
     = None);
  check "column type default"
    ((Option.get (Views_table.column_of_property (wmap [ "db/ident", Wire.Keyword "p/x" ]))).Views_state.c_type
     = "default");
  (* cell_value: direct attr then block/properties fallback *)
  let blk =
    wmap
      [ "block/title", Wire.String "T"
      ; "block/properties", wmap [ "p/x", Wire.Int 9 ] ]
  in
  let col_title = { Views_state.c_id = "block/title"; c_name = ""; c_type = "default"; c_prop = None; c_disable_hide = false; c_many = false } in
  let col_px = { col_title with Views_state.c_id = "p/x" } in
  let col_miss = { col_title with Views_state.c_id = "p/y" } in
  check "cell direct" (Views_table.cell_value blk col_title = Wire.String "T");
  check "cell props fallback" (Views_table.cell_value blk col_px = Wire.Int 9);
  check "cell miss" (Views_table.cell_value blk col_miss = Wire.Nil);
  (* fmt_cell_value: datetime columns format ints, others use prop_text *)
  let col_dt = { col_title with Views_state.c_type = "datetime" } in
  check "fmt datetime"
    (let s = Views_table.fmt_cell_value col_dt (Wire.Int64 1700000000000L) in
     String.length s = 16 && String.get s 4 = '-' && String.get s 10 = ' ');
  eqs "fmt non-datetime int" "7"
    (Views_table.fmt_cell_value col_title (Wire.Int 7));
  (* prop_text has no Int64 case, so a non-datetime Int64 renders
     empty *)
  eqs "fmt non-datetime int64" ""
    (Views_table.fmt_cell_value col_title (Wire.Int64 7L));
  eqs "fmt string" "v"
    (Views_table.fmt_cell_value col_title (Wire.String "v"));
  check "sortable"
    (Views_table.sortable col_title
    && not (Views_table.sortable { col_title with c_id = "select" })
    && Views_table.sortable
         { col_title with c_id = "block.temp/refs-count" });
  let empty_col =
    Option.get (Views_table.column_of_property (wmap [ "db/ident", Wire.Keyword "p/y" ]))
  in
  let blocks = Hashtbl.create 1 in
  Hashtbl.add blocks "row1" blk;
  let state =
    { (Views_state.empty_vstate ()) with
      loading = false
    ; columns = [ col_title; empty_col ]
    ; blocks
    ; data = Views_wire.VFlat
        { rows = [ "row1" ]; count = 1; previews = Hashtbl.create 0; qprops = [] } }
  in
  let inst =
    Views_state.make_with_state ~sched:(Signal.scheduler ())
      ~kind:(Views_state.KTagPage "tag") ~feature:"class-objects"
      ~owner:Wire.Nil state
  in
  let complete = Views_state.get inst in
  check "tag tables show empty property columns by default"
    (Views_table.visible_columns complete = [ col_title; empty_col ]);
  let hidden =
    { complete with hidden_explicit = true; hidden = Views_state.Sset.singleton empty_col.c_id }
  in
  check "tag tables respect manually hidden empty property columns"
    (Views_table.visible_columns hidden = [ col_title ]);
  check "node table columns retain readable minimum widths"
    (Views_table.column_layout_min_width inst complete
       (Views_table.title_column ()) = 180
     && Views_table.column_layout_min_width inst complete
          (Views_table.created_column ()) = 150
     && Views_table.column_layout_min_width inst complete empty_col = 110)

(* ---- popups_state ---- *)

let ac_it ?group label =
  Popups_state.mk_item ~key:label ~label ?group Popups_state.Noop

let mk_ac kind =
  { Popups_state.kind; anchor = None; previous_results = None
  ; flip = None; flipx = None; query = ""
  ; tpos = 0; tlen = 0
  ; items = []; chosen = 0; auuid = ""; editor = None; title_editor = None; replaced_source = None }

let test_popups_state () =
  let base = Ui_services.dom_body () in
  let owned_picker =
    { base with
      Ui_services.closest =
        (function
        | "[data-popup-owner=\"block-context-menu\"]" -> Some base
        | _ -> None) }
  in
  let outside = { base with Ui_services.closest = (fun _ -> None) } in
  check "nested context-menu picker retains popup ownership"
    (Popups_state.inside owned_picker);
  check "unrelated outside target remains outside popup ownership"
    (not (Popups_state.inside outside));
  List.iter (fun (name, units, source, caret, text, options, expected) ->
    let model = Edit_model.create ~units source in
    let model = Edit_model.select model ~anchor:caret ~focus:caret in
    let output = Wire.Array [Wire.Array
      [Wire.kw "editor/input"; Wire.String text; Edn.parse options]] in
    let result = try Option.map (fun steps ->
      let model = List.fold_left (fun model step -> step model) model steps in
      model.Edit_model.source, model.caret) (Popups_state.configured_steps output)
      with Popups_state.Unsupported_configured_input -> None in
    check ("Configured input " ^ name) (result = expected))
    [ "custom pattern", Edit_model.U16, "left//query", 11, "X",
      "{:last-pattern \"//\"}", Some ("left X", 6)
    ; "skip pattern", Edit_model.U16, "left", 4, "X",
      "{:last-pattern :skip-check}", Some ("leftX", 5)
    ; "blank pattern", Edit_model.U16, "left", 4, "X",
      "{:last-pattern \"\"}", Some ("left X", 6)
    ; "web Unicode blank pattern", Edit_model.U16, "left", 4, "X",
      {js|{:last-pattern " "}|js}, Some ("left X", 6)
    ; "native Unicode blank pattern", Edit_model.Bytes, "left", 4, "X",
      "{:last-pattern \"\194\160\"}", Some ("left X", 6)
    ; "end pattern", Edit_model.U16, "a /cmdTAIL|suffix", 6, "X",
      "{:end-pattern \"|\"}", Some ("a X |suffix", 3)
    ; "zero truncate", Edit_model.U16, "ab/cd", 5, "X",
      "{:backward-truncate-number 0}", Some ("ab/cd", 5)
    ; "truncate", Edit_model.U16, "ab/cd", 5, "X",
      "{:backward-truncate-number 2}", Some ("ab/X", 4)
    ; "native split surrogate truncate", Edit_model.Bytes, "A\240\159\152\128", 5, "X",
      "{:backward-truncate-number 1}", None
    ; "native whole surrogate truncate", Edit_model.Bytes, "A\240\159\152\128", 5, "X",
      "{:backward-truncate-number 2}", Some ("AX", 2)
    ; "single breakline", Edit_model.U16, "x\n\nrest", 1, "Q",
      "{:last-pattern :skip-check :only-breakline? true}", Some ("xQ\nrest", 2)
    ; "tag spacing", Edit_model.U16, "#[[query", 8, "[[X]]",
      "{:last-pattern \"[[\"}", Some ("#[[X]]", 6)
    ; "native UTF-16 backward", Edit_model.Bytes, "/cmd", 4,
      "\228\184\128\228\186\140", "{:backward-pos 2}",
      Some ("\228\184\128\228\186\140", 0)
    ; "web UTF-16 backward", Edit_model.U16, "/cmd", 4,
      {js|一二|js}, "{:backward-pos 2}", Some ({js|一二|js}, 0)
    ; "unsupported function", Edit_model.U16, "/cmd", 4, "X",
      "{:postfix-fn custom-function}", None
    ; "block input midline", Edit_model.U16, "left/cmd", 8, "X",
      "{:type \"block\"}", Some ("left \nX", 7)
    ; "properties input midline", Edit_model.U16, "left", 4, "X",
      "{:type \"properties\" :last-pattern :skip-check}", Some ("left\nX", 6)
    ; "block input beginning of line", Edit_model.U16, "left\n", 5, "X",
      "{:type \"block\" :last-pattern :skip-check}", Some ("left\nX", 6)
    ; "other input type", Edit_model.U16, "/cmd", 4, "X",
      "{:type :block}", Some ("X", 1)
    ; "native page ref CJK prefix", Edit_model.Bytes,
      "\228\184\173[[\230\150\135", 8, "[[\233\161\181]]",
      "{:last-pattern \"[[\" :command :page-ref}",
      Some ("\228\184\173[[\233\161\181]]", 10)
    ; "web page ref CJK suffix", Edit_model.U16, {js|a[[x中|js}, 4,
      {js|[[页]]|js}, "{:last-pattern \"[[\" :command :page-ref}",
      Some ({js|a[[页]]中|js}, 6)
    ; "page ref non-CJK adjacency", Edit_model.U16, "a[[x", 4,
      {js|[[页]]|js}, "{:last-pattern \"[[\" :command :page-ref}",
      Some ({js|a [[页]]|js}, 7)
    ];
  let configured_model = Edit_model.select
      (Edit_model.create ~units:Edit_model.U16 "/cmd") ~anchor:4 ~focus:4 in
  let output = Edn.parse
      "[[:editor/input \"AB\" {:type \"block\"}] [:editor/cursor-back 1] \
        [:editor/input \"C\" {:type \"properties\" :last-pattern :skip-check}]]" in
  let result = Option.map (fun steps ->
      let model = List.fold_left (fun model step -> step model) configured_model steps in
      model.Edit_model.source, model.caret)
      (Popups_state.configured_steps ~at_block_start:true output) in
  check "Configured input preserves initial context across ordered steps"
    (result = Some ("ACB", 2));
  (* fuzzy_score: subsequence match, first*1000 + span *)
  check "fuzzy h1" (Fuzzy.score "h1" "Heading 1" > 0.);
  check "fuzzy te 1" (Fuzzy.score "te 1" "template 1" > 0.);
  check "fuzzy no subseq" (Fuzzy.score "acb" "abc" = 0.);
  check "fuzzy empty needle" (Fuzzy.score "" "abc" > 0.);
  check "fuzzy too long" (Fuzzy.score "abc" "ab" = 0.);
  check "fuzzy case" (Fuzzy.score "abc" "ABC" > 0.);
  check "contains_ci" (I18n.contains_ci "Hello World" "world");
  check "contains_ci miss" (not (I18n.contains_ci "abc" "z"));
  check "contains_ci empty" (I18n.contains_ci "abc" "");
  check "substring lookup keeps empty search semantics"
    (I18n.contains "" "" && I18n.contains_ci "Text" "" && I18n.index_ci "Text" "" = None);
  check "substring lookup preserves case and mixed-language suffixes"
    (I18n.contains "a中B" "中B" && not (I18n.contains "a中B" "中b")
     && I18n.index_ci "a中B" "中b" = Some 1 && I18n.index_ci "a中B" "中bb" = None);
  (* with_headers: banner only on group transitions, only when shown *)
  let items =
    [ ac_it ~group:"g1" "Alpha"; ac_it ~group:"g1" "Beta"
    ; ac_it ~group:"g2" "Gamma"; ac_it "Solo" ]
  in
  let hs = Popups_state.with_headers true items in
  check "headers on transitions"
    (match hs with
     | [ a; b; c; d ] ->
         a.Popups_state.ai_hdr = Some "g1" && b.ai_hdr = None
         && c.ai_hdr = Some "g2" && d.ai_hdr = None
         && a.ai_idx = 0 && d.ai_idx = 3
     | _ -> false);
  check "headers off"
    (List.for_all
       (fun (i : Popups_state.ac_item) -> i.ai_hdr = None)
       (Popups_state.with_headers false items));
  (* filter_slash: fuzzy on label+group; cljs keeps group headers when filtered *)
  let f0 = Popups_state.filter_slash "" items in
  check "filter_slash empty keeps all" (List.length f0 = 4);
  let f1 = Popups_state.filter_slash "alp" items in
  check "filter_slash fuzzy" (List.length f1 = 1);
  check "filter_slash keeps headers"
    ((List.hd f1).Popups_state.ai_hdr = Some "g1");
  let f_head = Popups_state.filter_slash "g2" items in
  check "filter_slash matches group name" (List.length f_head = 1
    && (List.hd f_head).Popups_state.ai_label = "Gamma");
  (match Popups_state.filter_slash "zzzzz" items with
   | [ f ] ->
       check "filter_slash fallback"
         (f.Popups_state.ai_key = "editor.slash/no-matched-commands"
          && f.Popups_state.ai_label = I18n.t "editor.slash/no-matched-commands")
   | _ -> check "filter_slash fallback" false);
  check "filter_slash whitespace closes"
    (Popups_state.filter_slash_result " " items = Popups_state.Slash_close);
  (* query_closed per kind *)
  let closed kind q = Popups_state.query_closed (mk_ac kind) q in
  check "emoji allows shortcode characters"
    (List.for_all (fun q -> not (closed Popups_state.Emoji_search q))
       [""; "smile"; "+1"; "-1"; "heart_eyes"; "woman-technologist"]);
  check "emoji ends on whitespace, punctuation and a second colon"
    (List.for_all (closed Popups_state.Emoji_search) [" "; "smile:"; ":"; ")"; "/"; "x\n"]);
  let triggers s = Popups_state.emoji_trigger_at Edit_model.U16 s (String.length s - 1) in
  check "emoji starts at a word boundary"
    (List.for_all triggers [":"; "Hello :"; "line\n:"; "tab\t:"]);
  check "emoji accepts Unicode whitespace on web and native"
    (triggers {js|　:|js} && triggers {js| :|js}
     && Popups_state.emoji_trigger_at Edit_model.Bytes "\227\128\128:" 3
     && Popups_state.emoji_trigger_at Edit_model.Bytes "\194\160:" 2);
  check "emoji leaves times, URLs, properties and inline code alone"
    (not (List.exists triggers ["10:"; "https:"; "property:"; "::"])
     && not (Popups_state.emoji_trigger_at Edit_model.U16 "`code :`" 6));
  check "qc page_ref"
    (closed Popups_state.Page_ref "a]" && not (closed Popups_state.Page_ref "ab"));
  check "qc slash"
    (closed Popups_state.Slash "\n" && not (closed Popups_state.Slash "x"));
  check "qc tag" (closed Popups_state.Tag_search "\n");
  check "qc embed_ref" (closed Popups_state.Embed_ref "\n");
  (* nlp date helpers *)
  eqs "nlp key" "date.nlp/next-week"
    (Popups_state.nlp_i18n_key "Next week");
  check "nlp names"
    (List.length Popups_state.nlp_en_names = 33
    && List.mem "Tomorrow" Popups_state.nlp_en_names);
  (* cljs page-search-aux: blank [[ takes the first 10 nlp
     date pages; the full set remains available once the query is typed. *)
  let popup = Popups_state.make (Signal.scheduler ()) in
  check "empty page-ref lists 10 nlp dates"
    (let items = Popups_state.page_items_for popup Popups_state.Page_ref "" in
     List.length items = 10
     && List.hd items |> fun it -> it.Popups_state.ai_key = "nlp:Today"
     && not (List.exists (fun it -> it.Popups_state.ai_key = "nlp:Last year") items));
  popup.Popups_state.page_exact_titles := [ "Exist" ];
  check "exact page title suppresses New page row"
    (let items = Popups_state.page_items_for popup Popups_state.Page_ref "Exist" in
     not (List.exists (fun it -> it.Popups_state.ai_key = "new:Exist") items));
  popup.Popups_state.page_exact_titles := [];
  check "unmatched page query offers New page"
    (let items = Popups_state.page_items_for popup Popups_state.Page_ref "Exist" in
     List.exists (fun it -> it.Popups_state.ai_key = "new:Exist") items);
  let tag_choice title class_id =
    Popups_state.{ label = title; title; alias = None; class_id; icon = None; flashcard_class = false; show_chip = true }
  in
  popup.Popups_state.tag_titles := [ tag_choice "MyTag" 1; tag_choice "Task" 2 ];
  popup.Popups_state.tag_page_class := [ tag_choice "Page" 3 ];
  check "empty tag query excludes Page class"
    (let items = Popups_state.page_items_for popup Popups_state.Tag_search "" in
     not (List.exists (fun it -> it.Popups_state.ai_label = "Page") items)
     && List.exists (fun it -> it.Popups_state.ai_label = "MyTag") items);
  check "non-empty tag query can match Page class"
    (let items = Popups_state.page_items_for popup Popups_state.Tag_search "Pag" in
     List.exists (fun it -> it.Popups_state.ai_label = "Page") items);
  check "A substring match takes precedence over creating a new tag"
    (match Popups_state.page_items_for popup Popups_state.Tag_search "yTa" with
     | [{ ai_act = Tag_apply { title = "MyTag"; class_id = 1; _ }; _ }; { ai_act = Tag_create "yTa"; _ }] -> true
     | _ -> false);
  popup.Popups_state.tag_titles := [ tag_choice "Project Alpha" 4 ];
  popup.Popups_state.tag_exact_titles := [ "Project Alpha" ];
  check "trailing space reuses an existing multiword tag"
    (match Popups_state.page_items_for popup Popups_state.Tag_search "Project Alpha " with
     | [ { ai_act = Tag_apply { title = "Project Alpha"; class_id = 4; _ }; _ } ] -> true
     | _ -> false);
  check "new tag trims surrounding whitespace without removing internal spaces"
    (match Popups_state.page_items_for popup Popups_state.Tag_search "Launch Plan " with
     | [ { ai_key = "new:Launch Plan"; ai_act = Tag_create "Launch Plan"; _ } ] -> true
     | _ -> false);
  let cards = ["Card", "logseq.class/Card"; "Cards", "logseq.class/Cards";
               "Card sample", "user.class/Card-sample"] in
  popup.Popups_state.tag_titles :=
    Popups_state.class_titles_of (List.mapi
      (fun id (title, ident) ->
         Wire.Map [ Wire.kw "db/id", Wire.Int (id + 10)
                  ; Wire.kw "db/ident", Wire.kw ident
                  ; Wire.kw "block/title", Wire.String title ]) cards);
  let saved = !model_stub in
  model_stub := {saved with Model.graph_config =
    Wire.Map [Wire.kw "feature/enable-flashcards?", Wire.Bool false]};
  List.iter (fun query ->
    let labels = Popups_state.page_items_for popup Popups_state.Tag_search query
      |> List.map (fun item -> item.Popups_state.ai_label) in
    check ("disabled flashcards filter built-in tags for query " ^ query)
      (List.mem "Card sample" labels && not (List.mem "Card" labels || List.mem "Cards" labels)))
    [""; "Car"];
  model_stub := saved;
  let now = Dates.date_now () in
  let ms_diff en = Popups_state.nlp_date_of en -. now in
  check "nlp tomorrow" (ms_diff "Tomorrow" > 86000000. && ms_diff "Tomorrow" < 87000000.);
  check "nlp yesterday" (ms_diff "Yesterday" < -86000000.);
  check "nlp next week" (ms_diff "Next week" > 604700000.);
  check "nlp today" (abs_float (ms_diff "Today") < 5000.);
  check "nlp unknown" (abs_float (ms_diff "Bogus") < 5000.);
  let monday = Dates.make ~year:2026 ~month:11 ~day:16 ~hours:15 () in
  List.iter (fun (prefix, days) ->
    List.iter2 (fun (weekday, _) expected ->
      let actual = Dates.fields (Popups_state.nlp_date_of ~now:monday (prefix ^ " " ^ weekday)) in
      check ("nlp " ^ prefix ^ " " ^ weekday)
        (actual.year = 2026 && actual.month = 11 && actual.day = expected))
      Popups_state.nlp_weekdays days)
    ["Last",[9;10;11;12;13;14;15];"This",[16;17;18;19;20;21;22];"Next",[23;24;25;26;27;28;29]];
  List.iter (fun (term, year, month, day) ->
    let actual = Dates.fields (Popups_state.nlp_date_of ~now:monday term) in
    check ("nlp period " ^ term) (actual.year = year && actual.month = month && actual.day = day))
    ["This week",2026,11,15;"This month",2026,11,1;"This year",2026,1,1;"Last year",2025,11,16];
  let sunday = Dates.make ~year:2026 ~month:11 ~day:15 () in
  check "nlp next Monday on Sunday uses the upcoming Monday"
    ((Dates.fields (Popups_state.nlp_date_of ~now:sunday "Next Monday")).day = 16);
  let with_month_end_clock : (unit -> Dates.fields) -> Dates.fields =
    [%mel.raw {js|function (read) {
      const { mock } = require("node:test");
      mock.timers.enable({ apis: ["Date"], now: new Date(2026, 9, 31, 12, 34, 56, 789) });
      try { return read(); } finally { mock.timers.reset(); }
    }|js}]
  in
  let next_month =
    with_month_end_clock (fun () -> Dates.fields (Popups_state.nlp_date_of "Next month"))
  in
  check "nlp next month"
    (next_month =
       { year = 2026; month = 12; day = 1; wday = 2
       ; hours = 12; minutes = 34; seconds = 56; ms = 789 });
  check "nlp next year"
    ((Dates.fields (Popups_state.nlp_date_of "Next year")).year
     = (Dates.fields now).year + 1);
  (* kind mappings *)
  eqs "ac class slash" "cp__commands-slash"
    (Popups_state.ac_class_of_kind Popups_state.Slash);
  eqi "trigger len slash" 1 (Popups_state.trigger_len_of_kind Popups_state.Slash);
  eqi "trigger len page_ref" 2
    (Popups_state.trigger_len_of_kind Popups_state.Page_ref);
  eqi "trigger len embed_ref" 0
    (Popups_state.trigger_len_of_kind Popups_state.Embed_ref);
  eqs "trigger text page" "[["
    (Popups_state.trigger_text_of_kind Popups_state.Page_ref);
  eqs "popup ref slash" "commands"
    (Popups_state.popup_ref_of_kind Popups_state.Slash);
  let previous_creators = !Popups_state.webview_asset_creators_hook in
  Fun.protect ~finally:(fun () -> Popups_state.webview_asset_creators_hook := previous_creators)
    (fun () ->
      Popups_state.webview_asset_creators_hook := (fun () ->
        [ "logseq-excalidraw", "excalidraw", "Excalidraw whiteboard", None
        ; "logseq-tldraw", "tldr", "tldraw whiteboard", None
        ; "other", "sketch", "Sketch board", None ]);
      let items = Popups_state.slash_items ~statuses:[] ~priorities:[] ~has_heading:false in
      let has key rows = List.exists (fun (i : Popups_state.ac_item) -> i.ai_key = key) rows in
      check "Whiteboard creators stay out of the slash menu"
        (not (has "webview-asset.logseq-excalidraw/excalidraw" items
              || has "webview-asset.logseq-tldraw/tldr" items));
      check "Other plugin creators remain searchable"
        (has "webview-asset.other/sketch" (Popups_state.filter_slash_matches "sketch" items)));
  (* slash_items: clear-heading gated on has_heading *)
  check "slash has clear-heading"
    (List.exists
       (fun (i : Popups_state.ac_item) -> i.ai_key = "editor.slash/clear-heading")
       (Popups_state.slash_items ~statuses:[] ~priorities:[] ~has_heading:true));
  check "slash no clear-heading"
    (not
       (List.exists
          (fun (i : Popups_state.ac_item) ->
            i.ai_key = "editor.slash/clear-heading")
          (Popups_state.slash_items ~statuses:[] ~priorities:[] ~has_heading:false)));
  check "slash has heading levels"
    (List.exists
       (fun (i : Popups_state.ac_item) -> i.ai_key = "heading-3")
       (Popups_state.slash_items ~statuses:[] ~priorities:[] ~has_heading:false));
  check "Autocomplete does not preview classes hidden on the node"
    (match Popups_state.class_titles_of [wmap [
       "db/id", Wire.Int 43; "block/title", Wire.String "Private";
       "logseq.property.class/hide-from-node", Wire.Bool true]] with
     | [{show_chip=false; _}] -> true
     | _ -> false);
  check "class_titles"
    (Popups_state.class_titles_of
       [ wmap
           [ "db/id", Wire.Int 42; "block/title", Wire.String "Cls"
           ; "logseq.property/icon", wmap [ "id", Wire.String "ico" ]
           ; "block/alias", Wire.List [ wmap [ "block/title", Wire.String "Al" ] ] ] ]
     = Popups_state.
         [ { label = "Cls"; title = "Cls"; alias = None; class_id = 42; icon = Some "ico"; flashcard_class = false; show_chip = true }
         ; { label = "Cls -> alias: Al"; title = "Cls"; alias = Some "Al"; class_id = 42; icon = Some "ico"; flashcard_class = false; show_chip = true } ]);
  check "class_titles no title"
    (Popups_state.class_titles_of [ wmap [ "x", Wire.Int 1 ] ] = []);
  (* detail_obj *)
  let d = Popups_state.detail_obj [ "a", Json.String "v" ] in
  check "detail_obj"
    (match d with
     | Json.Object ps -> List.assoc_opt "a" ps = Some (Json.String "v")
     | _ -> false)

(* ---- editor_actions pure helpers ---- *)

let test_calc_variables () =
  check "Calculator assignments and named functions share one block environment"
    (Render_calc.results "a = 10\na*2\nsqrt(9)" = ["10"; "20"; "3"]);
  check "An empty calculator retains its empty line" (Render_calc.results "" = [""]);
  check "Calculator bindings do not leak to a fresh block"
    (Render_calc.results "a" = ["?"])

let test_calc_error_lines () =
  check "Calculator errors preserve subsequent result positions"
    (Render_calc.results "1/0\nbad(\n2+2\n" = ["Infinity"; "?"; "4"]);
  List.iter (fun (source, expected) ->
    check ("Calculator decimal precision: " ^ source)
      (Render_calc.results source = expected))
    [ "0.1+0.2\n1/3\n1e20+1",
      ["0.3"; "0.33333333333333333333"; "100000000000000000001"]
    ; "a=9007199254740993\na*3\na-9007199254740992",
      ["9007199254740993"; "27021597764222979"; "1"]
    ; "-2/3\n1/6\n0/0\n-1/0\n0.000000000000000000005/1",
      ["-0.66666666666666666667"; "0.16666666666666666667"; "NaN"; "-Infinity";
       "0.00000000000000000001"]
    ; "1e20-1\n2^70\n2^-3\n0.01*0.02\n1e-23",
      ["99999999999999999999"; "1.18059162071741130342e+21"; "0.125"; "0.0002"; "1e-23"]
    ; "1e\n.\n1..2\nlast\n2+2", ["?"; "?"; "?"; "?"; "4"]
    ; "0-0.01\n0.01-0\n-0.01+0\n0*1e-20", ["-0.01"; "0.01"; "-0.01"; "0"]
    ; "sqrt(2)\nsqrt(1e60)\nsqrt(-1)\nsqrt(0)",
      ["1.4142135623730950488"; "1e+30"; "NaN"; "0"]
    ; "sin(0.5)\nln(2)\nexp(1)",
      ["0.479425538604203"; "0.6931471805599453"; "2.718281828459045"]
    ; "", [""] ]

let test_editor_actions () =
  let b = block ~children:[ block "c1" "C1"; block "c2" "C2" ] "b" "B" in
  (match Editor_actions.move_children_ops b "tgt" with
   | [ op ] -> (
       match op_name_args op with
       | Some ("move-blocks", [ Wire.List uuids; Wire.Uuid "tgt"; Wire.Map _ ]) ->
           check "move_children uuids"
             (List.filter_map Wire.as_uuid uuids = [ "c1"; "c2" ])
       | _ -> check "move_children op" false)
   | _ -> check "move_children op" false);
  check "move_children empty"
    (Editor_actions.move_children_ops (block "x" "X") "t" = []);
  (match Editor_actions.move_children_except_ops b "c1" "tgt" with
   | [ op ] -> (
       match op_name_args op with
       | Some ("move-blocks", [ Wire.List uuids; _; _ ]) ->
           check "move_children_except"
             (List.filter_map Wire.as_uuid uuids = [ "c2" ])
       | _ -> check "move_children_except" false)
   | _ -> check "move_children_except" false);
  check "move_children_except all skipped"
    (Editor_actions.move_children_except_ops
       (block ~children:[ block "c1" "C" ] "b" "B") "c1" "t"
     = []);
  check "is_parent_of"
    (Editor_actions.is_parent_of b "c2"
    && not (Editor_actions.is_parent_of b "b"));
  eqi "index_of" 1 (Editor_actions.index_of [ "a"; "b" ] "b");
  eqi "index_of miss" (-1) (Editor_actions.index_of [ "a" ] "z");
  eqs "file_ext" "png" (Editor_actions.file_ext "a/b.PNG");
  eqs "file_ext none" "" (Editor_actions.file_ext "noext");
  eqs "file_ext trailing" "" (Editor_actions.file_ext "x.");
  eqs "file_title" "a/b" (Editor_actions.file_title "a/b.png");
  eqs "file_title dotfile" ".x" (Editor_actions.file_title ".x");
  eqs "file_title none" "noext" (Editor_actions.file_title "noext");
  (match
     Editor_actions.asset_block_map ~uuid:"u" ~title:"t" ~ext:"png" ~size:5
       ~checksum:"cs"
   with
   | Wire.Map _ as m ->
       check "asset map"
         (Wire.map_get_uuid m "block/uuid" = Some "u"
         && Wire.map_get_string m "block/title" = Some "t"
         && Wire.map_get_string m "logseq.property.asset/type" = Some "png"
         && Wire.map_get_int m "logseq.property.asset/size" = Some 5
         && Wire.map_get_string m "logseq.property.asset/checksum" = Some "cs"
         && Wire.get m "block/tags"
            = Some (Wire.Set [ Wire.Keyword "logseq.class/Asset" ]))
   | _ -> check "asset map" false);
  (* Ops.last_inserted_uuid *)
  check "last_inserted"
    (Outliner_ops.last_inserted_uuid
       (Some
          (wmap
             [ "result"
             , wmap
                 [ "blocks"
                 , Wire.Array
                     [ wmap [ "block/uuid", Wire.Uuid "u1" ]
                     ; wmap [ "block/uuid", Wire.Uuid "u2" ] ] ] ]))
     = Some "u2");
  check "last_inserted none" (Outliner_ops.last_inserted_uuid None = None);
  check "last_inserted empty"
    (Outliner_ops.last_inserted_uuid
       (Some (wmap [ "result", wmap [ "blocks", Wire.Array [] ] ]))
     = None);
  (* model route_page-backed pure fns *)
  let saved_model = !model_stub in
  set_page
    (Some
      (page
         [ block ~children:[ block "ca" "CA" ] "a" "A"
         ; block ~children:[ block "gc" "GC" ] "p1" "P1"
         ; block ~children:[ block "gc2" "GC2" ] "p2" "P2"
         ; { (block "top" "T") with
             Model.block_order_list = Some "number" } ]));
  check "is_descendant"
    (Editor_actions.is_descendant "gc" "p1"
    && not (Editor_actions.is_descendant "gc" "p2")
    && not (Editor_actions.is_descendant "p1" "gc"));
  check "same_parent"
    (Editor_actions.same_parent "gc" "gc" = true
    && Editor_actions.same_parent "gc" "gc2" = false
    && Editor_actions.same_parent "gc" "top" = false
    && Editor_actions.same_parent "a" "top" = true);
  let target uuid = Option.get (Editor_state.find uuid) in
  check "boundary_merge allowed same top-level"
    (Editor_actions.boundary_merge_allowed
       (block ~children:[ block "x" "X" ] "a" "A") (target "top"));
  check "boundary_merge blocked cross-parent"
    (not
       (Editor_actions.boundary_merge_allowed
          (block ~children:[ block "x" "X" ] "a" "A") (target "gc")));
  check "boundary_merge childless always ok"
    (Editor_actions.boundary_merge_allowed (block "a" "A") (target "gc"));
  let comment = {(block "comment" "Comment") with Model.block_is_comment = true} in
  let comments_area = {(block "area" "") with Model.block_is_comments_area = true} in
  check "Boundary merges must preserve Comments and Comment blocks"
    (not (Editor_actions.boundary_merge_allowed comment (target "gc"))
     && not (Editor_actions.boundary_merge_allowed (target "a") comments_area));
  let sel = Editor_state.String_set.of_list [ "p1"; "gc"; "top" ] in
  check "has_selected_ancestor"
    (Editor_actions.has_selected_ancestor sel "gc"
    && not (Editor_actions.has_selected_ancestor sel "gc2")
    && not (Editor_actions.has_selected_ancestor sel "top"));
  check "range_between"
    (Editor_actions.range_between "gc" "top" = [ "gc"; "p2"; "gc2"; "top" ]);
  check "range_between reversed"
    (Editor_actions.range_between "top" "gc" = [ "gc"; "p2"; "gc2"; "top" ]);
  check "flat_uuids"
    (Editor_actions.flat_uuids () = [ "a"; "ca"; "p1"; "gc"; "p2"; "gc2"; "top" ]);
  let ordered = Option.get (Editor_state.find "top") in
  let unordered = Option.get (Editor_state.find "p1") in
  let top_level = lazy (Some (None, 0)) in
  let numbered_parent = {ordered with Model.block_children = [ordered; ordered]} in
  let nested index = lazy (Some (Some numbered_parent, index)) in
  check "drop_own_order_list ok"
    (Editor_actions.drop_own_order_list "top" ordered "  " top_level);
  check "a trailing empty numbered child can outdent"
    (not (Editor_actions.drop_own_order_list "top" ordered "  " (nested 1)));
  check "an empty numbered child before another item exits the list in place"
    (Editor_actions.drop_own_order_list "top" ordered "  " (nested 0));
  check "drop_own_order_list nonempty"
    (not (Editor_actions.drop_own_order_list "top" ordered "text" top_level));
  check "drop_own_order_list no prop"
    (not (Editor_actions.drop_own_order_list "p1" unordered "  " top_level));
  check "library_context false" (not (Editor_actions.library_context ~scope:"main" ()));
  let register scope page_is_library =
    Editor_state.register_block_source ~scope ~kind:Editor_state.Outliner
      ~page_is_library (fun () -> []) in
  let close_library = register "sidebar-library" true in
  let close_notes = register "sidebar-notes" false in
  check "sidebar Library uses its own outline on a normal route"
    (Editor_actions.library_context ~scope:"sidebar-library" ());
  set_page
    (Some { (page []) with Model.page_is_library = true });
  check "library_context true" (Editor_actions.library_context ~scope:"main" ());
  check "normal sidebar edits stay blocks on a Library route"
    (not (Editor_actions.library_context ~scope:"sidebar-notes" ()));
  close_library ();
  close_notes ();
  model_stub := saved_model

(* ---- update: remaining arms ---- *)

let test_update2 () =
  let m0 = Model.initial in
  let rtc =
    { Model.rtc_lock = true; rtc_ws_state = "on"; rtc_graph_uuid = None
    ; rtc_local_tx = Some 3; rtc_remote_tx = Some 4
    ; rtc_pending_local = 1; rtc_failed_local = 0
    ; rtc_pending_asset = 2; rtc_pending_server = 3
    ; rtc_online_users = []; rtc_missing_files = [] }
  in
  let m2 = Update.update m0 (Action.Rtc_state rtc) in
  check "rtc_state sets" (m2.Model.rtc = Some rtc);
  let m3 = Update.update m2 Action.Rtc_state_clear in
  check "rtc cleared" (m3.Model.rtc = None);
  (* Boot_graph_ready clears stale rtc of the previous graph conn *)
  let m4 = Update.update m2 (Action.Boot_graph_ready ("logseq_db_y",Wire.Map [])) in
  check "boot clears rtc"
    (m4.Model.rtc = None && m4.phase = Model.Ready
    && m4.repo = Some "logseq_db_y")

(* ---- decode: rtc_of_wire ---- *)

let test_decode_rtc () =
  let w =
    wmap
      [ "rtc-state", wmap [ "ws-state", Wire.Keyword "open" ]
      ; "graph-uuid", Wire.Uuid "00000000-0000-4000-8000-000000000085"
      ; "rtc-lock", Wire.Bool true
      ; "local-tx", Wire.Int 7
      ; "remote-tx", Wire.Int64 8L
      ; "unpushed-block-update-count", Wire.Int 1
      ; "pending-asset-ops-count", Wire.Int 2
      ; "pending-server-ops-count", Wire.Int 3 ]
  in
  let r = Decode.rtc_of_wire w in
  check "rtc decode"
    (r.Model.rtc_ws_state = "open" && r.rtc_lock = true
    && r.rtc_graph_uuid = Some "00000000-0000-4000-8000-000000000085"
    && r.rtc_local_tx = Some 7 && r.rtc_remote_tx = Some 8
    && r.rtc_pending_local = 1 && r.rtc_pending_asset = 2
    && r.rtc_pending_server = 3);
  let r2 = Decode.rtc_of_wire (Wire.Map []) in
  check "rtc decode defaults"
    (r2.Model.rtc_ws_state = "" && r2.rtc_lock = false
    && r2.rtc_graph_uuid = None
    && r2.rtc_local_tx = None && r2.rtc_pending_local = 0)

(* ---- properties_data ---- *)

let test_properties_data () =
  check "untag" (Properties_data.untag (Wire.Tagged ("t", Wire.Int 3)) = Wire.Int 3);
  check "untag plain" (Properties_data.untag (Wire.Int 3) = Wire.Int 3);
  check "entity_id" (Properties_data.entity_id_of (wmap [ "db/id", Wire.Int 9 ]) = Some 9);
  check "entity_uuid tagged"
    (Properties_data.entity_uuid_of
       (Wire.Tagged ("x", wmap [ "block/uuid", Wire.Uuid "u" ]))
     = Some "u");
  check "entity_title"
    (Properties_data.entity_title_of (wmap [ "block/title", Wire.String "t" ]) = Some "t");
  check "ident_entry_id"
    (Properties_data.ident_entry_id (wmap [ "db/id", Wire.Int 2 ]) = Some 2);
  check "ident_entry_ident"
    (Properties_data.ident_entry_ident (wmap [ "db/ident", Wire.Keyword "p/x" ]) = Some "p/x");
  check "ident_entry non-map" (Properties_data.ident_entry_id (Wire.Int 1) = None);
  check "tag_idents"
    (Properties_data.tag_idents
       (wmap
          [ "block/tags"
          , Wire.Set [ wmap [ "db/ident", Wire.Keyword "a/b" ]; Wire.Int 1 ] ])
     = [ "a/b" ]);
  let prop =
    wmap
      [ "block/title", Wire.String "Prop"
      ; "logseq.property/type", Wire.Keyword "number"
      ; "db/cardinality", Wire.Keyword "db.cardinality/many"
      ; "logseq.property/hide?", Wire.Bool true
      ; "logseq.property/hide-empty-value", Wire.Bool true
      ; "property/closed-values", Wire.List [ Wire.Int 1 ]
      ; ( "logseq.property/ui-position"
        , wmap [ "db/ident", Wire.Keyword "logseq.property.ui-position/block-left" ] )
      ; "logseq.property/default-value", Wire.Int 99 ]
  in
  let row =
    Wire.Map
      [ (Wire.String "property-id", Wire.Keyword "p/prop")
      ; (Wire.String "property", prop)
      ; (Wire.String "value", Wire.Nil) ]
  in
  check "row_ident" (Properties_data.row_ident row = Some "p/prop");
  check "row_title" (Properties_data.row_title row = "Prop");
  eqs "row_type" "number" (Properties_data.row_type row);
  eqs "row_type default" "default"
    (Properties_data.row_type (Wire.Map [ (Wire.String "property", Wire.Map []) ]));
  check "row_many" (Properties_data.row_many row);
  check "row_many single"
    (not
       (Properties_data.row_many
          (Wire.Map
             [ ( Wire.String "property"
               , wmap [ "db/cardinality", Wire.Keyword "db.cardinality/one" ] ) ])));
  check "row_closed" (Properties_data.row_closed_values row = [ Wire.Int 1 ]);
  check "row_hidden" (Properties_data.row_hidden row);
  check "row_hide_empty" (Properties_data.row_hide_empty row);
  check "row_position"
    (Properties_data.row_position row = "block-left");
  check "row_position default"
    (Properties_data.row_position (Wire.Map [])
     = "properties");
  check "row_effective default"
    (Properties_data.row_effective_value row = Wire.Int 99);
  let rowv =
    Wire.Map
      [ (Wire.String "property", prop)
      ; (Wire.String "value", Wire.Int 5) ]
  in
  check "row_effective own" (Properties_data.row_effective_value rowv = Wire.Int 5);
  (match Properties_data.row_with_effective_value row with
   | Wire.Map _ as r' ->
       check "row_with_effective" (Properties_data.row_value r' = Wire.Int 99)
   | _ -> check "row_with_effective" false);
  check "row_with_effective unchanged"
    (Properties_data.row_with_effective_value rowv = rowv);
  eqs "value_display int" "5" (Properties_data.value_display (Wire.Int 5));
  eqs "value_display set" "a, b"
    (Properties_data.value_display
       (Wire.Set [ Wire.String "a"; Wire.String "b" ]));
  eqs "value_display ref" "T"
    (Properties_data.value_display (wmap [ "block/title", Wire.String "T" ]));
  eqs "value_display ref name" "n"
    (Properties_data.value_display (wmap [ "block/name", Wire.String "n" ]));
  eqs "value_display nil" "" (Properties_data.value_display Wire.Nil);
  eqs "value_display kw" "k/v" (Properties_data.value_display (Wire.Keyword "k/v"));
  eqs "value_display float int" "3" (Properties_data.value_display (Wire.Float 3.0));
  check "value_empty"
    (Properties_data.value_empty_p Wire.Nil
    && Properties_data.value_empty_p (Wire.String "  ")
    && Properties_data.value_empty_p (Wire.Set [])
    && not (Properties_data.value_empty_p (Wire.Int 0))
    && not (Properties_data.value_empty_p (Wire.Set [ Wire.Nil ])));
  check "value_elems scalar" (Properties_data.value_elems (Wire.Int 1) = [ Wire.Int 1 ]);
  check "value_elems nil" (Properties_data.value_elems Wire.Nil = []);
  (* split_display / positioned_rows *)
  (match
     Properties_data.split_display
       (wmap
          [ "full-properties", Wire.List [ row ]
          ; "hidden-properties", Wire.List [ row ] ])
   with
   | r, h -> check "split_display" (List.length r = 1 && List.length h = 1));
  check "split_display none"
    (Properties_data.split_display (Wire.Map []) = ([], []));
  let block_w =
    wmap
      [ ( "block.temp/positioned-properties"
        , wmap [ "pos-a", Wire.List [ wmap [ "db/ident", Wire.Keyword "p/x" ] ] ] )
      ; "p/x", wmap [ "logseq.property/value", Wire.Int 8 ] ]
  in
  (match Properties_data.positioned_rows block_w "pos-a" with
   | [ r ] ->
       check "positioned row"
         (Properties_data.row_ident r = Some "p/x"
         && Properties_data.row_value r = Wire.Int 8)
   | _ -> check "positioned row" false);
  check "positioned missing" (Properties_data.positioned_rows block_w "zzz" = [])

(* ---- sidebar_state ---- *)

let test_sidebar_favorite_order () =
  let original = ["a"; "b"; "c"] in
  check "favorite moves preserve every identity at the target's original index"
    (List.for_all (fun (source, target, expected) ->
       Sidebar_state.favorite_order ~source ~target original = expected)
      [ ("a", "c", ["b"; "c"; "a"])
      ; ("c", "a", ["c"; "a"; "b"])
      ; ("a", "b", ["b"; "a"; "c"])
      ; ("b", "a", ["b"; "a"; "c"])
      ; ("b", "b", original)
      ; ("gone", "b", original)
      ; ("a", "gone", original) ]
     && Sidebar_state.favorite_order ~source:"a" ~target:"b" [] = []);
  check "favorite downward outside drop moves the source to the end"
    (Sidebar_state.favorite_order_end ~source:"a" original = ["b"; "c"; "a"]
     && Sidebar_state.favorite_order_end ~source:"c" original = original
     && Sidebar_state.favorite_order_end ~source:"gone" original = original)

let test_sidebar_recents () =
  let previous = Ui_services.storage_get "recent-pages" in
  Fun.protect
    ~finally:(fun () ->
      match previous with
      | Some value -> Ui_services.storage_set "recent-pages" value
      | None -> Ui_services.storage_remove "recent-pages")
    (fun () ->
      Ui_services.storage_set "recent-pages" "{}";
      List.iter (Sidebar_state.push_recent "first") (List.init 16 (fun i -> i + 1));
      Sidebar_state.push_recent "second" 99;
      Sidebar_state.push_recent "first" 5;
      check "recent navigation keeps insertion order, limit and graph isolation"
        (Sidebar_state.recent_ids_of_storage "first" = List.init 15 (fun i -> 16 - i)
         && Sidebar_state.recent_ids_of_storage "second" = [99]))

let test_sidebar_state () =
  let p = page [ block "b" "B" ] in
  eqs "page_key uuid" "u:p" (Sidebar_state.page_key p);
  eqs "page_key dbid" "d:5"
    (Sidebar_state.page_key
       { p with Model.page_uuid = None; page_db_id = Some 5 })

let test_pane_document () =
  let child = block "child" "Child" in
  let document = Pane_document.of_page
      (page [ block ~children:[ child ] "root" "Root" ]) in
  let changed key uuid = [ Subs_state.watch_key_uuid key uuid ] in
  check "a pane follows its page and every descendant"
    (List.for_all (fun affected -> Pane_document.affected_by affected document)
      [ changed "entity" "p"; changed "children" "root"; changed "entity" "child"
      ; []; [ Wire.Array [ Wire.Keyword "page-membership" ] ] ]);
  check "a pane ignores other pages"
    (not (Pane_document.affected_by (changed "entity" "other") document));
  check "new rows keep the pane frame"
    (Pane_document.same_frame document { document with blocks = [ child ] });
  check "a new title replaces the pane frame"
    (not (Pane_document.same_frame document { document with title = "Renamed" }))

(* ---- settings_state / cards_state / graphs_ops / boot ---- *)

let test_settings_state () =
  eqs "settings lc" "foo" (Settings_state.page_name_lc " /Foo/ ");
  eqs "settings lc ns" "a/b" (Settings_state.page_name_lc "a/b");
  eqs "settings lc all slashes" "" (Settings_state.page_name_lc "///");
  (* map_assoc updates keyword keys only; string keys untouched *)
  let kvs =
    [ (Wire.Keyword "k", Wire.Int 0); (Wire.String "s", Wire.Int 9) ]
  in
  check "map_assoc update"
    (Settings_state.map_assoc "k" (Wire.Int 1) kvs
     = [ (Wire.Keyword "k", Wire.Int 1); (Wire.String "s", Wire.Int 9) ]);
  check "map_assoc insert"
    (Settings_state.map_assoc "n" (Wire.Int 2) kvs
     = kvs @ [ (Wire.Keyword "n", Wire.Int 2) ]);
  check "map_assoc string key no match"
    (Settings_state.map_assoc "s" (Wire.Int 2) kvs
     = kvs @ [ (Wire.Keyword "s", Wire.Int 2) ]);
  check "map_dissoc"
    (Settings_state.map_dissoc "k" kvs = [ (Wire.String "s", Wire.Int 9) ]);
  check "map_dissoc keeps strings"
    (Settings_state.map_dissoc "s" kvs = kvs)

let test_cards_state () =
  check "cards elems"
    (Wire.elems (Wire.Set [ Wire.Int 1 ]) = [ Wire.Int 1 ]);
  check "cards elems other" (Wire.elems Wire.Nil = []);
  (* uuid refs -> names; spaced names keep [[..]] *)
  check "refs_to_names"
    (Cards_state.refs_to_names "x [[u1]] #[[u2]] and #u3"
       [ ("u1", "A"); ("u2", "B C"); ("u3", "D") ]
     = "x [[A]] #[[B C]] and #u3");
  check "refs_to_names untouched"
    (Cards_state.refs_to_names "plain" [ ("u", "T") ] = "plain");
  let saved = !model_stub in
  let previous_cards = !Cards_state.st_ref in
  let source = Signal.(value (state (scheduler ()) Model.initial)) in
  let cards = Cards_state.init source in
  Fun.protect
    ~finally:(fun () ->
      Cards_state.close cards;
      model_stub := saved;
      Cards_state.st_ref := previous_cards)
    (fun () ->
       let pane_cards = Cards_state.create (Signal.scheduler ()) in
       model_stub := Model.initial;
       Cards_state.start_all_cards pane_cards;
       check "embedded review starts in the all-cards scope"
         (Runtime.signal_get pane_cards.Cards_state.status = Cards_state.Ready
          && Runtime.signal_get pane_cards.Cards_state.sel = -1
          && !(pane_cards.Cards_state.selected_deck_eid) = None);
       Cards_state.close pane_cards;
       model_stub := {Model.initial with Model.graph_config =
         Wire.Map [ Wire.kw "feature/enable-flashcards?", Wire.Bool false ]};
       Cards_state.open_cards None;
       check "disabled flashcards block the modal entry point"
         (Runtime.signal_get cards.Cards_state.status = Cards_state.Closed);
       Cards_state.start_all_cards pane_cards;
       Runtime.signal_set pane_cards.Cards_state.phase "init";
       Cards_state.advance_phase pane_cards;
       Cards_state.select_deck pane_cards 0;
       check "disabled flashcards gate pane startup and review callbacks"
         (Runtime.signal_get pane_cards.Cards_state.status = Cards_state.Closed
          && Runtime.signal_get pane_cards.Cards_state.phase = "init"
          && Runtime.signal_get pane_cards.Cards_state.sel = -1))

let test_shared_card_grade ~finish =
  let saved = !model_stub and previous_worker = !Runtime.worker in
  model_stub := {Model.initial with repo=Some "shared-review"};
  let block = wmap ["db/id", Wire.Int 42; "block/title", Wire.String "Question";
                    "block/uuid", Wire.Uuid "34284146-ab13-418f-95f2-ab3628b05131";
                    "block/created-at", Wire.Int 1000] in
  let writes = ref 0 in
  ignore (Fake_worker.install (fun name _ -> match name with
    | "thread-api/get-fsrs-due-card-block-ids" -> Wire.Array [Wire.Int 42]
    | "thread-api/get-blocks" -> Wire.Array [wmap ["id", Wire.Int 42; "block", block]]
    | "thread-api/pull" -> block
    | "thread-api/apply-outliner-ops" -> incr writes; wmap []
    | _ -> Wire.Array []));
  let pane () = Cards_state.create (Signal.scheduler ()) in
  let first = pane () and second = pane () in
  List.iter Cards_state.start_all_cards [first; second];
  let settle f = ignore (Js.Global.setTimeout ~f 0) in
  settle (fun () ->
    List.iter Cards_state.advance_phase [first; second];
    Cards_state.rate first "good";
    check "A pending grade disables ratings in both panes"
      (Runtime.signal_get first.grading && Runtime.signal_get second.grading);
    Cards_state.rate second "easy";
    (* Re-enter the same deck before the asynchronous write completes. *)
    Cards_state.start_all_cards first;
    settle (fun () ->
      check "Concurrent ratings write one schedule" (!writes = 1);
      check "Both the reopened deck and its sibling finish the card"
        (List.for_all (fun (st : Cards_state.t) ->
           Runtime.signal_get st.pos = 1 && not (Runtime.signal_get st.grading)) [first; second]);
      List.iter Cards_state.close [first; second];
      Runtime.worker := previous_worker;
      model_stub := saved;
      finish ()))

let test_cards_retry ~finish =
  let saved = !model_stub and previous_cards = !Cards_state.st_ref
  and previous_worker = !Runtime.worker in
  Cards_state.st_ref := None;
  model_stub := {Model.initial with repo=Some "flashcards-retry-fixture"};
  let cards = Cards_state.init Signal.(value (state (scheduler ()) Model.initial)) in
  let fail_decks = ref true in
  let worker = Fake_worker.install (fun name _ ->
    if name = "thread-api/get-fsrs-card-block-ids" then Wire.Int 0 else Wire.Array []) in
  Runtime.worker := Some {worker with invoke_fn=(fun name args ->
      if name = "thread-api/q" && !fail_decks then
        Js.Promise.reject (Failure "deck fixture unavailable")
      else worker.invoke_fn name args)};
  Cards_state.open_cards None;
  check "Flashcards waits for the first result before showing the modal"
    (Runtime.signal_get cards.Cards_state.status = Cards_state.Opening);
  ignore (Js.Global.setTimeout ~f:(fun () ->
    check "A rejected deck load leaves Flashcards open with a retry state"
      (Runtime.signal_get cards.Cards_state.status = Cards_state.Failed);
    fail_decks := false;
    Cards_state.reload cards;
    ignore (Js.Global.setTimeout ~f:(fun () ->
      check "Retry distinguishes an empty deck from a failed load"
        (Runtime.signal_get cards.Cards_state.status = Cards_state.Ready
         && not (Runtime.signal_get cards.Cards_state.has_cards));
      Cards_state.close cards;
      Cards_state.open_cards None;
      model_stub := {Model.initial with repo=Some "another-graph"};
      ignore (Js.Global.setTimeout ~f:(fun () ->
        check "A pending flashcard session closes when the graph changes"
          (Runtime.signal_get cards.Cards_state.status = Cards_state.Closed);
        Cards_state.st_ref := previous_cards;
        Runtime.worker := previous_worker;
        model_stub := saved;
        finish ()) 0)) 0)) 0)

(* frontend.handler.search-test: the SDK search handler resolves a string
   page filter through the worker before invoking block search. *)
let test_sdk_search_page_filter ~finish =
  let saved = !model_stub and previous_worker = !Runtime.worker in
  let repo = "sdk-search-page-filter" in
  let calls = ref [] in
  let worker =
    { Worker_client.invoke_fn = (fun name args ->
          calls := !calls @ [ name, args ];
          Js.Promise.resolve
            (match name with
             | "thread-api/pull" -> Wire.Map [ Wire.kw "db/id", Wire.Int 42 ]
             | "thread-api/search-blocks" -> Wire.List []
             | _ -> Wire.Nil))
    ; on_message = (fun _ _ -> ())
    ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())
    }
  in
  model_stub := { Model.initial with Model.repo = Some repo };
  Runtime.worker := Some worker;
  let options = Js.Dict.empty () in
  Js.Dict.set options "pageDbId" (Js.Json.string "page-name");
  Js.Dict.set options "limit" (Js.Json.number 5.);
  ignore
    (let open Promise_ext in
     let* _ =
       Sdk_read.search (Js.Json.string "needle") (Js.Json.object_ options)
         Js.Json.null Js.Json.null
     in
     let pull_resolves_page =
       List.exists
         (fun (name, args) ->
           name = "thread-api/pull"
           && args
              = [ Wire.String repo
                ; Wire.Array [ Wire.kw "db/id" ]
                ; Wire.Array [ Wire.kw "block/name"; Wire.String "page-name" ] ])
         !calls
     in
     let search_uses_db_id =
       List.exists
         (fun (name, args) ->
           match name, args with
           | ( "thread-api/search-blocks"
             , [ Wire.String r; Wire.String "needle"; opts ] ) ->
               r = repo && Wire.get opts "page" = Some (Wire.String "42")
           | _ -> false)
         !calls
     in
     xfail "sdk search resolves a string page filter through the worker"
       (pull_resolves_page && search_uses_db_id);
     Runtime.worker := previous_worker;
     model_stub := saved;
     finish ();
     Js.Promise.resolve ())

(* frontend.handler.export-test/export-sqlite-db-on-web-uses-file-system-writable:
   when the browser exposes showSaveFilePicker, SQLite export should stream
   the worker snapshot through the picker instead of falling back to a silent
   blob download. *)
let test_web_sqlite_export_save_picker ~finish =
  let open Promise_ext in
  let previous_worker = !Runtime.worker
  and previous_model = !model_stub in
  let repo = "logseq_db_team/fieldlogseq_db_notes\\archive" in
  let picked = ref [] in
  let writes = ref [] in
  let capture_save_file_picker : (string -> unit) -> (string -> unit) -> unit -> unit =
    [%mel.raw {|function(pick, write) {
      const previous = window.showSaveFilePicker;
      window.showSaveFilePicker = (opts) => {
        pick((opts && opts.suggestedName) || "");
        return Promise.resolve({createWritable() {
          return Promise.resolve({
            write() { write("write"); return Promise.resolve(); },
            close() { write("close"); return Promise.resolve(); }
          });
        }});
      };
      return () => { window.showSaveFilePicker = previous; };
    }|}]
  in
  let restore_picker = capture_save_file_picker
      (fun name -> picked := !picked @ [ name ])
      (fun event -> writes := !writes @ [ event ]) in
  let restore () =
    restore_picker ();
    Runtime.worker := previous_worker;
    model_stub := previous_model;
    finish ()
  in
  Runtime.worker :=
    Some
      { Worker_client.invoke_fn = (fun name _args ->
            Js.Promise.resolve
              (if name = "thread-api/export-db-binary"
               then Wire.Binary ""
               else Wire.Nil))
      ; on_message = (fun _ _ -> ())
      ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
  model_stub := { Model.initial with Model.repo = Some repo };
  let valid_suggested_name name =
    let prefix = "logseq_db_team_fieldlogseq_db_notes_archive_" in
    Str_util.starts_with_ci name prefix
    && Str_util.ends_with name ".sqlite"
    && String.length name > String.length prefix + 7 + 1
  in
  ignore
    ((let* () = Exporter.export_binary () in
      let* () =
        Js.Promise.make (fun ~resolve ~reject:_ ->
            ignore
              (Js.Global.setTimeout ~f:(fun () ->
                   let value = () in
                   resolve value [@u])
                10))
      in
      check "Web SQLite export uses the File System Access save picker"
        (List.exists valid_suggested_name !picked && !writes = [ "write"; "close" ]);
      restore ();
      Js.Promise.resolve ())
     |> Js.Promise.catch (fun error ->
          Ui_services.log_error ("web sqlite export test failed", error);
          restore ();
          Js.Promise.resolve ()))

(* frontend.handler.user-test: refreshed tokens keep the existing refresh token,
   and logout asks the worker to discard the persisted E2EE password before
   clearing the auth session. *)
let test_user_token_lifecycle ~finish =
  let open Promise_ext in
  let restore_storage key = function
    | Some value -> Ui_services.storage_set key value
    | None -> Ui_services.storage_remove key
  in
  let previous_id = Ui_services.storage_get "id-token"
  and previous_access = Ui_services.storage_get "access-token"
  and previous_refresh = Ui_services.storage_get "refresh-token"
  and previous_worker = !Runtime.worker in
  let restore () =
    restore_storage "id-token" previous_id;
    restore_storage "access-token" previous_access;
    restore_storage "refresh-token" previous_refresh;
    Runtime.worker := previous_worker;
    finish ()
  in
  Ui_services.storage_set "refresh-token" "refresh-existing";
  ignore
    ((let* () = Platform.save_auth_tokens "id-v2" "access-v2" "" in
      check "Saving refreshed auth tokens preserves the existing refresh token"
        (Ui_services.storage_get "refresh-token" = Some "refresh-existing");
      let* () = Platform.save_auth_tokens "id-v3" "access-v3" "refresh-new" in
      check "A Cognito refresh token replaces the stored one"
        (Ui_services.storage_get "id-token" = Some "id-v3"
         && Ui_services.storage_get "access-token" = Some "access-v3"
         && Ui_services.storage_get "refresh-token" = Some "refresh-new");
      let calls = ref [] in
      ignore
        (Fake_worker.install (fun name _ ->
             calls := !calls @ [ name ];
             Wire.Nil));
      let* () = Rtc_flows.sign_out () in
      check "Logout asks the worker to clear the persisted E2EE password"
        (List.mem "thread-api/clear-e2ee-password" !calls);
      check "Logout clears all stored auth tokens"
        (Ui_services.storage_get "id-token" = None
         && Ui_services.storage_get "access-token" = None
         && Ui_services.storage_get "refresh-token" = None);
      restore ();
      Js.Promise.resolve ())
     |> Js.Promise.catch (fun error ->
          Ui_services.log_error ("user token lifecycle test failed", error);
          restore ();
          Js.Promise.resolve ()))

(* frontend.handler.common.page-test/delete-page and after-page-renamed:
   deleting or renaming the configured default-home page must update
   :default-home without dropping its sidebar configuration. *)
let test_page_home_config_updates ~finish =
  let open Promise_ext in
  let previous_worker = !Runtime.worker
  and previous_model = !model_stub in
  let repo = "logseq_db_page_home_config" in
  let uuid = "11111111-1111-1111-1111-111111111111" in
  let initial_config = "{:default-home {:page \"Old Page\" :sidebar [\"Contents\"]}}" in
  let file_content = ref (Wire.String initial_config) in
  let calls = ref [] in
  let restore () =
    Runtime.worker := previous_worker;
    model_stub := previous_model;
    Sdk_config.set_global_config (Wire.Map []);
    finish ()
  in
  let transacted_contents () =
    List.filter_map
      (fun (name, args) ->
        match name, args with
        | ( "thread-api/transact"
          , [ Wire.String _; Wire.Array [ file ]; _; _ ] ) -> (
            match Wire.map_get_string file "file/content" with
            | Some content -> Some content
            | None -> None)
        | _ -> None)
      !calls
  in
  let contains needle text = Str_util.contains text needle in
  Runtime.worker :=
    Some
      { Worker_client.invoke_fn = (fun name args ->
            calls := !calls @ [ name, args ];
            Js.Promise.resolve
              (match name with
               | "thread-api/get-file-content" -> !file_content
               | "thread-api/pull" ->
                   Wire.Map
                     [ Wire.kw "block/uuid", Wire.Uuid uuid
                     ; Wire.kw "block/title", Wire.String "Old Page" ]
               | "thread-api/apply-outliner-ops" ->
                   Wire.Map [ Wire.kw "result", Wire.Nil ]
               | _ -> Wire.Nil))
      ; on_message = (fun _ _ -> ())
      ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
  model_stub := { Model.initial with Model.repo = Some repo
    ; graph_config = Wire.Map [ Wire.kw "default-home", Wire.Map [ Wire.kw "page", Wire.String "Old Page"; Wire.kw "sidebar", Wire.Array [ Wire.String "Contents" ] ] ] };
  ignore
    ((let* () = Page_ops.rename uuid "New Page" in
      check "Page rename uses the atomic worker rename op"
        (List.exists
           (fun (name, args) ->
             match name, args with
             | ( "thread-api/apply-outliner-ops"
               , [ Wire.String r
                 ; Wire.Array
                     [ Wire.Array
                         [ Wire.Keyword "rename-page"
                         ; Wire.Array [ Wire.Uuid u; Wire.String "New Page" ] ] ]
                 ; _ ] ) -> r = repo && u = uuid
             | _ -> false)
           !calls);
      check "Renaming the default home page updates default-home config"
        (List.exists
           (fun content ->
             contains ":page \"New Page\"" content
             && not (contains ":page \"Old Page\"" content)
             && contains ":sidebar" content)
           (transacted_contents ()));
      calls := [];
      file_content := Wire.String initial_config;
      let* () = Page_ops.delete uuid in
      check "Page delete uses the atomic worker delete op"
        (List.exists
           (fun (name, args) ->
             match name, args with
             | ( "thread-api/apply-outliner-ops"
               , [ Wire.String r
                 ; Wire.Array
                     [ Wire.Array
                         [ Wire.Keyword "delete-page"
                         ; Wire.Array [ Wire.Uuid u; Wire.Map [] ] ] ]
                 ; _ ] ) -> r = repo && u = uuid
             | _ -> false)
           !calls);
      check "Deleting the default home page clears only its default-home page entry"
        (List.exists
           (fun content ->
             not (contains ":page \"Old Page\"" content)
             && contains ":sidebar" content)
           (transacted_contents ()));
      restore ();
      Js.Promise.resolve ())
     |> Js.Promise.catch (fun error ->
          Ui_services.log_error ("page home config test failed", error);
          restore ();
          Js.Promise.resolve ()))

(* frontend.handler.db-based.sync-test/rtc-start-syncs-auth-state-before-db-sync-start:
   the worker must receive the auth app state before db-sync-start tries to
   open the remote-graph websocket. LUI also awaits the sync config because
   daemon transports do not preserve un-awaited invocation ordering. *)
let test_rtc_start_ordering ~finish =
  let open Promise_ext in
  let restore_storage key = function
    | Some value -> Ui_services.storage_set key value
    | None -> Ui_services.storage_remove key
  in
  let previous_id = Ui_services.storage_get "id-token"
  and previous_access = Ui_services.storage_get "access-token"
  and previous_refresh = Ui_services.storage_get "refresh-token"
  and previous_worker = !Runtime.worker
  and previous_cache = !Graphs_ops.remote_cache in
  let restore () =
    restore_storage "id-token" previous_id;
    restore_storage "access-token" previous_access;
    restore_storage "refresh-token" previous_refresh;
    Runtime.worker := previous_worker;
    Graphs_ops.remote_cache := previous_cache;
    finish ()
  in
  let repo = "logseq_db_RTCOrdering" in
  let calls = ref [] in
  Runtime.worker :=
    Some
      { Worker_client.invoke_fn = (fun name args ->
            calls := !calls @ [ name, args ];
            Js.Promise.resolve Wire.Nil)
      ; on_message = (fun _ _ -> ())
      ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
  Ui_services.storage_set "id-token" "id-token";
  Ui_services.storage_set "access-token" "access-token";
  Ui_services.storage_set "refresh-token" "refresh-token";
  (match Rtc_flows.graph_session () with
   | Some session ->
       Graphs_ops.remote_cache :=
         Some
           ( session
           , [ { Graphs_ops.name = "RTCOrdering"
               ; uuid = "rtc-ordering-graph"
               ; e2ee = false
               ; role = "manager"
               ; ready = true
               ; schema_version = None
               ; created_at = None } ] )
   | None -> check "RTC ordering test has a graph session" false);
  Rtc_ops.start repo;
  let settle () =
    Js.Promise.make (fun ~resolve ~reject:_ ->
        ignore
          (Js.Global.setTimeout ~f:(fun () ->
               let value = () in
               resolve value [@u])
            0))
  in
  ignore
    ((let* () = settle () in
      let expected_payload =
        Wire.Map
          [ Wire.kw "git/current-repo", Wire.String repo
          ; Wire.kw "auth/id-token", Wire.String "id-token"
          ; Wire.kw "auth/access-token", Wire.String "access-token"
          ; Wire.kw "auth/refresh-token", Wire.String "refresh-token"
          ; Wire.kw "auth/oauth-client-id", Wire.String Rtc_ops.client_id
          ; Wire.kw "auth/oauth-token-url", Wire.String Rtc_ops.oauth_token_url
          ]
      in
      check "RTC start sends auth state, sync config, then db-sync-start"
        (!calls
         = [ "thread-api/sync-app-state", [ expected_payload ]
           ; "thread-api/set-db-sync-config", [ Rtc_ops.db_sync_config () ]
           ; "thread-api/db-sync-start", [ Wire.String repo ] ]);
      restore ();
      Js.Promise.resolve ())
     |> Js.Promise.catch (fun error ->
          Ui_services.log_error ("RTC start ordering test failed", error);
          restore ();
          Js.Promise.resolve ()))

(* frontend.handler.db-based.sync-test/rtc-start-skips-while-graph-upload-is-active
   and rtc-start-skips-when-remote-graph-is-not-ready-for-use: start must
   refuse an upload-in-progress or not-ready remote graph and stop sync instead
   of opening db-sync-start. *)
let test_rtc_start_readiness_gate ~finish =
  let open Promise_ext in
  let restore_storage key = function
    | Some value -> Ui_services.storage_set key value
    | None -> Ui_services.storage_remove key
  in
  let previous_id = Ui_services.storage_get "id-token"
  and previous_worker = !Runtime.worker
  and previous_transfer = !Graphs_ops.active_transfer
  and previous_cache = !Graphs_ops.remote_cache
  and previous_session = !Rtc_flows.graph_session_state
  and previous_graphs_meta = Ui_services.storage_get Graphs_meta.key in
  let restore () =
    restore_storage "id-token" previous_id;
    restore_storage Graphs_meta.key previous_graphs_meta;
    Runtime.worker := previous_worker;
    Graphs_ops.set_transfer previous_transfer;
    Graphs_ops.remote_cache := previous_cache;
    Rtc_flows.graph_session_state := previous_session;
    finish ()
  in
  let repo = "logseq_db_StartGate" in
  let remote ?(ready=true) () =
    { Graphs_ops.name = "StartGate"
    ; uuid = "start-gate-graph"
    ; e2ee = false
    ; role = "manager"
    ; ready
    ; schema_version = None
    ; created_at = None }
  in
  let calls = ref [] in
  let stop_requested () = List.exists (fun (name, _) -> name = "thread-api/db-sync-stop") !calls in
  let start_requested () = List.exists (fun (name, _) -> name = "thread-api/db-sync-start") !calls in
  let settle () =
    Js.Promise.make (fun ~resolve ~reject:_ ->
        ignore
          (Js.Global.setTimeout ~f:(fun () ->
               let value = () in
               resolve value [@u])
            10))
  in
  Runtime.worker :=
    Some
      { Worker_client.invoke_fn = (fun name args ->
            calls := !calls @ [ name, args ];
            Js.Promise.resolve Wire.Nil)
      ; on_message = (fun _ _ -> ())
      ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
  Ui_services.storage_set "id-token" "id-token";
  Rtc_flows.graph_session_state := None;
  (match Rtc_flows.graph_session () with
   | Some session -> Graphs_ops.remote_cache := Some (session, [ remote () ])
   | None -> check "RTC readiness test has a graph session" false);
  ignore
    ((Graphs_ops.set_transfer (Some (Graphs_ops.Uploading repo));
      Rtc_ops.start repo;
      let* () = settle () in
      check "RTC start skips db-sync-start while graph upload is active"
        ((not (start_requested ())) && stop_requested ());
      Graphs_ops.set_transfer None;
      calls := [];
      (match Rtc_flows.graph_session () with
       | Some session -> Graphs_ops.remote_cache := Some (session, [ remote ~ready:false () ])
       | None -> check "RTC readiness test keeps its graph session" false);
      Rtc_ops.start repo;
      let* () = settle () in
      check "RTC start skips db-sync-start when the remote graph is not ready"
        ((not (start_requested ())) && stop_requested ());
      calls := [];
      Graphs_meta.remember_uuid repo "start-gate-graph";
      Rtc_ops.start repo;
      let* () = settle () in
      check "RTC start resumes a linked graph whose repair snapshot is not ready"
        (start_requested () && not (stop_requested ()));
      Graphs_ops.set_transfer None;
      restore ();
      Js.Promise.resolve ())
     |> Js.Promise.catch (fun error ->
          Ui_services.log_error ("RTC readiness gate test failed", error);
          restore ();
          Js.Promise.resolve ()))

(* frontend.handler.db-based.sync-test/remote-graph-list-is-isolated-across-account-switch:
   a slow account-A response must not populate the remote-graph cache after
   the user has switched to account B. *)
let test_remote_graph_account_isolation ~finish =
  let open Promise_ext in
  let restore_storage key = function
    | Some value -> Ui_services.storage_set key value
    | None -> Ui_services.storage_remove key
  in
  let previous_id = Ui_services.storage_get "id-token"
  and previous_worker = !Runtime.worker
  and previous_cache = !Graphs_ops.remote_cache
  and previous_session = !Rtc_flows.graph_session_state in
  let restore () =
    restore_storage "id-token" previous_id;
    Runtime.worker := previous_worker;
    Graphs_ops.remote_cache := previous_cache;
    Rtc_flows.graph_session_state := previous_session;
    finish ()
  in
  let finish_request = ref None in
  Runtime.worker :=
    Some
      { Worker_client.invoke_fn = (fun name _args ->
            if name = "thread-api/db-sync-list-remote-graphs" then
              Js.Promise.make (fun ~resolve ~reject:_ ->
                  finish_request := Some (fun value -> resolve value [@u]))
            else Js.Promise.resolve Wire.Nil)
      ; on_message = (fun _ _ -> ())
      ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
  Ui_services.storage_set "id-token" "account-a";
  Graphs_ops.remote_cache := None;
  Rtc_flows.graph_session_state := None;
  let request = Graphs_ops.list_remote_graphs () in
  check "Remote graph list is loading for the first account"
    (Graphs_ops.remote_loading ());
  Ui_services.storage_set "id-token" "account-b";
  let graph =
    Wire.Map
      [ Wire.kw "graph-name", Wire.String "Sample"
      ; Wire.kw "graph-id", Wire.String "graph-id"
      ; Wire.kw "role", Wire.String "manager"
      ; Wire.kw "graph-ready-for-use?", Wire.Bool true ]
  in
  (match !finish_request with
   | Some finish -> finish (Wire.List [ graph ])
   | None -> check "Remote graph list reached the worker" false);
  ignore
    ((let* result = request in
      check "A stale account response resolves without remote graphs"
        (result = []);
      check "A stale account response does not populate the cache"
        (Graphs_ops.remote_graphs () = [] && not (Graphs_ops.remote_loading ()));
      restore ();
      Js.Promise.resolve ())
     |> Js.Promise.catch (fun error ->
          Ui_services.log_error ("remote graph account isolation test failed", error);
          restore ();
          Js.Promise.resolve ()))

(* frontend.handler.db-based.sync-test graph transfer mutex tests: a download
   or upload must reject before touching the worker while another graph
   transfer is active. *)
let test_transfer_operation_mutex ~finish =
  let open Promise_ext in
  let previous_worker = !Runtime.worker
  and previous_transfer = !Graphs_ops.active_transfer in
  let calls = ref [] in
  let restore () =
    Runtime.worker := previous_worker;
    Graphs_ops.set_transfer previous_transfer;
    finish ()
  in
  ignore
    (Fake_worker.install (fun name args ->
         calls := !calls @ [ name, args ];
         Wire.Nil));
  let rejected promise =
    (let* () = promise in Js.Promise.resolve false)
    |> Js.Promise.catch (fun _ -> Js.Promise.resolve true)
  in
  let remote =
    { Graphs_ops.name = "Demo"
    ; uuid = "graph-2"
    ; e2ee = false
    ; role = "manager"
    ; ready = true
    ; schema_version = None
    ; created_at = None }
  in
  ignore
    ((Graphs_ops.set_transfer (Some (Graphs_ops.Uploading "logseq_db_Demo"));
      let* download_rejected = rejected (Graphs_ops.download_remote remote) in
      check "Downloading a graph rejects while an upload is active"
        (download_rejected && !calls = []);
      Graphs_ops.set_transfer (Some (Graphs_ops.Downloading "graph-1"));
      let* upload_rejected =
        rejected (Graphs_ops.upload ~graph_e2ee:false "logseq_db_Demo")
      in
      check "Uploading a graph rejects while a download is active"
        (upload_rejected && !calls = []);
      Graphs_ops.set_transfer None;
      restore ();
      Js.Promise.resolve ())
     |> Js.Promise.catch (fun error ->
          Ui_services.log_error ("transfer mutex test failed", error);
          restore ();
          Js.Promise.resolve ()))

(* frontend.handler.db-based.sync-test/rtc-upload-graph-creates-remote-graph-as-not-ready
   and rtc-upload-graph-syncs-cleared-refresh-token: upload syncs auth state
   first, passes the requested e2ee flag to the worker, refreshes remote
   graphs, and restarts sync. *)
let test_rtc_upload_graph_flow ~finish =
  let open Promise_ext in
  let restore_storage key = function
    | Some value -> Ui_services.storage_set key value
    | None -> Ui_services.storage_remove key
  in
  let previous_id = Ui_services.storage_get "id-token"
  and previous_access = Ui_services.storage_get "access-token"
  and previous_refresh = Ui_services.storage_get "refresh-token"
  and previous_worker = !Runtime.worker
  and previous_model = !model_stub
  and previous_transfer = !Graphs_ops.active_transfer
  and previous_cache = !Graphs_ops.remote_cache
  and previous_session = !Rtc_flows.graph_session_state in
  let restore () =
    restore_storage "id-token" previous_id;
    restore_storage "access-token" previous_access;
    restore_storage "refresh-token" previous_refresh;
    Runtime.worker := previous_worker;
    model_stub := previous_model;
    Graphs_ops.set_transfer previous_transfer;
    Graphs_ops.remote_cache := previous_cache;
    Rtc_flows.graph_session_state := previous_session;
    finish ()
  in
  let repo = "logseq_db_UploadFlow" in
  let calls = ref [] in
  Runtime.worker :=
    Some
      { Worker_client.invoke_fn = (fun name args ->
            calls := !calls @ [ name, args ];
            Js.Promise.resolve
              (match name with
               | "thread-api/db-sync-upload-graph" ->
                   Wire.Map [ Wire.kw "graph-id", Wire.String "uploaded-graph" ]
               | "thread-api/db-sync-list-remote-graphs" ->
                   Wire.Array
                     [ Wire.Map
                         [ Wire.kw "graph-name", Wire.String "UploadFlow"
                         ; Wire.kw "graph-id", Wire.String "uploaded-graph"
                         ; Wire.kw "graph-e2ee?", Wire.Bool false
                         ; Wire.kw "graph-ready-for-use?", Wire.Bool true ] ]
               | _ -> Wire.Nil))
      ; on_message = (fun _ _ -> ())
      ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
  Ui_services.storage_set "id-token" "id-token";
  Ui_services.storage_set "access-token" "access-token";
  Ui_services.storage_remove "refresh-token";
  Rtc_flows.graph_session_state := None;
  model_stub := { Model.initial with Model.repo = Some repo };
  let settle () =
    Js.Promise.make (fun ~resolve ~reject:_ ->
        ignore
          (Js.Global.setTimeout ~f:(fun () ->
               let value = () in
               resolve value [@u])
            10))
  in
  ignore
    ((let* () = Graphs_ops.upload ~graph_e2ee:false repo in
      let* () = settle () in
      let first_calls = List.take 4 !calls in
      check "RTC upload syncs auth and config before uploading"
        (List.map fst first_calls
         = [ "thread-api/sync-app-state"
           ; "thread-api/set-db-sync-config"
           ; "thread-api/db-sync-upload-graph"
           ; "thread-api/db-sync-list-remote-graphs" ]);
      check "RTC upload preserves a cleared refresh token key"
        (match first_calls with
         | ("thread-api/sync-app-state", [ Wire.Map entries ]) :: _ ->
             List.exists
               (fun (key, value) ->
                 key = Wire.kw "auth/refresh-token" && value = Wire.Nil)
               entries
         | _ -> false);
      check "RTC upload passes the requested e2ee flag"
        (List.exists
           (fun (name, args) ->
             name = "thread-api/db-sync-upload-graph"
             && args = [ Wire.String repo; Wire.Bool false ])
           !calls);
      check "RTC upload refreshes graphs and starts sync"
        (List.exists (fun (name, _) -> name = "thread-api/db-sync-list-remote-graphs") !calls
         && List.exists
              (fun (name, args) ->
                name = "thread-api/db-sync-start" && args = [ Wire.String repo ])
              !calls);
      restore ();
      Js.Promise.resolve ())
     |> Js.Promise.catch (fun error ->
          Ui_services.log_error ("RTC upload flow test failed", error);
          restore ();
          Js.Promise.resolve ()))

(* frontend.handler.db-based.sync-test/remove-member-request-test,
   leave-graph-uses-current-user-test, and leave-graph-missing-user-test.
   Member management is a plain authenticated REST DELETE; it must not carry
   the worker client-revision header used by sync HTTP coercion. *)
let test_collaborator_member_requests ~finish =
  let open Promise_ext in
  let restore_storage key = function
    | Some value -> Ui_services.storage_set key value
    | None -> Ui_services.storage_remove key
  in
  let previous_id = Ui_services.storage_get "id-token"
  and previous_refresh = Ui_services.storage_get "refresh-token"
  and previous_worker = !Runtime.worker in
  let capture_fetch : (string -> string -> unit) -> (unit -> unit) =
    [%mel.raw {|function(capture) {
      const previous = globalThis.fetch;
      globalThis.fetch = (url, init) => {
        capture(String(url), JSON.stringify({
          method: init && init.method,
          headers: init && init.headers,
          body: init && init.body
        }));
        return Promise.resolve({
          ok: true,
          status: 200,
          json: () => Promise.resolve({ ok: true }),
          text: () => Promise.resolve('{"ok":true}')
        });
      };
      return () => { globalThis.fetch = previous; };
    }|}]
  in
  let restore_fetch = ref (fun () -> ()) in
  let restore () =
    !restore_fetch ();
    restore_storage "id-token" previous_id;
    restore_storage "refresh-token" previous_refresh;
    Runtime.worker := previous_worker;
    finish ()
  in
  let requests = ref [] in
  restore_fetch := capture_fetch (fun url init -> requests := !requests @ [ url, init ]);
  let jwt_user2 = "x.eyJzdWIiOiJ1c2VyLTIifQ.y" in
  let ensure_token = ref jwt_user2 in
  Runtime.worker :=
    Some
      { Worker_client.invoke_fn = (fun _name _args ->
            Js.Promise.resolve
              (Wire.Map [ Wire.kw "id-token", Wire.String !ensure_token ]))
      ; on_message = (fun _ _ -> ())
      ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
  Ui_services.storage_set "id-token" jwt_user2;
  Ui_services.storage_set "refresh-token" "refresh-token";
  ignore
    ((let* removed = Collaborators.leave_graph ~uuid:"graph-1" in
      check "Removing a collaborator accepts the REST success response" removed;
      let jwt_user1 = "x.eyJzdWIiOiJ1c2VyLTEifQ.y" in
      ensure_token := jwt_user1;
      Ui_services.storage_set "id-token" jwt_user1;
      let* left = Collaborators.leave_graph ~uuid:"graph-1" in
      check "Leaving a graph accepts the REST success response" left;
      Ui_services.storage_set "id-token" "token-without-user-claim";
      let* missing = Collaborators.leave_graph ~uuid:"graph-1" in
      check "Leaving a graph without a user claim does not issue a request"
        (not missing);
      let delete_requests =
        List.filter
          (fun (_url, init) ->
            Str_util.contains init "\"method\":\"DELETE\"")
          !requests
      in
      check "Member removal uses the member REST DELETE URL"
        (List.exists
           (fun (url, init) ->
             url = "https://api.logseq.io/graphs/graph-1/members/user-2"
             && Str_util.contains init ("Bearer " ^ jwt_user2)
             && not (Str_util.contains init "x-sync-client-revision"))
           delete_requests);
      check "Leaving a graph deletes the current user's own member row"
        (List.exists
           (fun (url, _init) ->
             url = "https://api.logseq.io/graphs/graph-1/members/user-1")
           delete_requests);
      check "The missing-user leave attempt stays below the REST layer"
        (List.length delete_requests = 2);
      restore ();
      Js.Promise.resolve ())
     |> Js.Promise.catch (fun error ->
          Ui_services.log_error ("collaborator member request test failed", error);
          restore ();
          Js.Promise.resolve ()))

(* frontend.handler.common.page-test/favorite-mutations-use-atomic-worker-commands:
   favorite writes go through the worker's atomic set-page-favorite command,
   not renderer-side transaction reconstruction. *)
let test_favorite_atomic_mutations ~finish =
  let repo = "favorite-atomic-fixture" in
  let scheduler = Signal.scheduler () in
  let ms =
    Signal.value
      (Signal.state scheduler
         { Model.initial with Model.repo = Some repo })
  in
  let owner = Signal.signal_owner ms in
  let st : Sidebar_state.t =
    { favorites = Signal.state owner []
    ; home_page = Signal.state owner None
    ; favorite_drop = Signal.state owner None
    ; recents = Signal.state owner []
    ; nav_checked = Signal.state owner []
    ; nav_tag_uuids = Signal.state owner []
    ; open_menu = Signal.state owner ""
    ; groups_collapsed = Signal.state owner []
    ; left_width = Signal.state owner 0.
    ; viewport_w = Signal.state owner 0.
    }
  in
  let previous_worker = !Runtime.worker
  and previous_model_signal = !Sidebar_state.model_signal
  and previous_model = !model_stub in
  let calls = ref [] in
  let favorite = ref false in
  ignore
    (Fake_worker.install (fun name args ->
         calls := !calls @ [ (name, args) ];
         (match name, args with
          | "thread-api/favorited-page?", _ -> Wire.Bool !favorite
          | "thread-api/set-page-favorite", [ _; _; Wire.Bool value ] ->
              favorite := value;
              Wire.Nil
          | _ -> Wire.Nil)));
  Sidebar_state.model_signal := Some ms;
  let uuid = "11111111-1111-1111-1111-111111111111" in
  Sidebar_state.toggle_favorite_uuid st uuid;
  cmds_after 12 (fun () ->
    Sidebar_state.unfavorite st uuid;
    cmds_after 12 (fun () ->
      let operations =
        List.filter_map
          (fun (name, args) ->
            match name, args with
            | "thread-api/favorited-page?", [ Wire.String r; Wire.Uuid u ] ->
                Some (`Read (r, u))
            | ( "thread-api/set-page-favorite"
              , [ Wire.String r; Wire.Uuid u; Wire.Bool value ] ) ->
                Some (`Write (r, u, value))
            | _ -> None)
          !calls
      in
      check "Favorite mutations read state and use atomic worker commands"
        (operations
         = [ `Read (repo, uuid); `Write (repo, uuid, true)
           ; `Write (repo, uuid, false) ]);
      let other_uuid = "22222222-2222-2222-2222-222222222222" in
      let favorite_page page_uuid =
        { (Test_check.page []) with Model.page_uuid = Some page_uuid }
      in
      Runtime.signal_set st.favorites
        [ favorite_page uuid; favorite_page other_uuid ];
      calls := [];
      model_stub := { !model_stub with Model.repo = Some repo };
      Sidebar_state.finish_favorite_drag st ~repo
        (Some
           { Sidebar_state.drop_source = other_uuid
           ; drop_target = uuid
           ; drop_placement = Drag_drop.Before
           ; drop_at_end = false });
      check "Favorite reorder optimistically applies the dropped order"
        (List.filter_map
           (fun (page : Model.page) -> page.Model.page_uuid)
           (Runtime.signal_get st.favorites)
         = [ other_uuid; uuid ]);
      cmds_after 12 (fun () ->
        check "Favorite reorder uses the atomic worker command before refreshing"
          (!calls
           = [ ( "thread-api/reorder-favorites"
               , [ Wire.String repo
                 ; Wire.Array [ Wire.Uuid other_uuid; Wire.Uuid uuid ] ] )
             ; ( "thread-api/get-favorite-pages"
               , [ Wire.String repo ] ) ]);
        Sidebar_state.model_signal := previous_model_signal;
        Runtime.worker := previous_worker;
        model_stub := previous_model;
        finish ())))

let test_graphs_ops () =
  check "invalid_chars"
    (Graphs_ops.invalid_chars "a:b*c+d" = [ ':'; '*'; '+' ]);
  check "invalid_chars ok" (Graphs_ops.invalid_chars "MyGraph" = []);
  let cjk = String.concat "" (List.init 80 (fun _ -> {js|中|js})) in
  check "new graph accepts exactly 255 UTF-8 bytes including the OPFS prefix"
    (not (Graphs_ops.invalid_name (cjk ^ "ab")));
  check "new graph rejects 256 UTF-8 bytes before submitting"
    (Graphs_ops.invalid_name (cjk ^ {js|中|js}));
  check "web graph rejects the db storage prefix at the start"
    (Graphs_ops.invalid_name "logseq_db_notes");
  check "web graph rejects the db storage prefix when embedded"
    (Graphs_ops.invalid_name "notes-logseq_db_suffix");
  check "web validation reports invalid graph name reasons"
    (List.map Platform.validate_graph_name
       [ "notes-logseq_db_suffix"; "."; cjk ^ {js|中|js} ^ "logseq_db_"; "notes.v2" ]
     = [ Some Platform.Db_version_prefix; Some Platform.Reserved_name
       ; Some Platform.Name_too_long; None ]);
  check "new graph rejects a single dot path segment"
    (Graphs_ops.invalid_name ".");
  check "new graph rejects a parent directory path segment"
    (Graphs_ops.invalid_name "..");
  check "new graph still accepts dotted normal names"
    (not (Graphs_ops.invalid_name "notes.v2"));
  let previous_send = !Runtime.app_send in
  let state = ref Model.initial in
  Fun.protect ~finally:(fun () -> Runtime.app_send := previous_send) (fun () ->
    Runtime.app_send := (fun action -> state := Update.update !state action; true);
    for _ = 1 to 2 do Graphs_ops.warn_invalid_name (cjk ^ {js|中|js}) done;
    check "repeated long names show one temporary warning"
      (match !state.Model.toasts with
       | [{Model.toast_duration = Some ms; _}] -> ms > 0
       | _ -> false);
    Graphs_ops.warn_invalid_name "notes-logseq_db_suffix";
    check "embedded db storage prefix keeps the browser warning"
      (match !state.Model.toasts with
       | {Model.toast_text = text; toast_kind = "error"; _} :: _ ->
           text = I18n.t "graph.validation/name-db-prefix-browser-error"
       | _ -> false));
  eqs "short_name" "MyGraph" (Graphs_ops.short_name "logseq_db_MyGraph");
  eqs "short_name other" "other" (Graphs_ops.short_name "other");
  check "is_demo exact" (Graphs_ops.is_demo "logseq_db_Demo");
  check "is_demo suffix" (Graphs_ops.is_demo "logseq_db_xDemo");
  check "is_demo short" (not (Graphs_ops.is_demo "Demo"));
  check "is_demo no" (not (Graphs_ops.is_demo "logseq_db_x"));
  let saved = !model_stub in
  model_stub := {saved with Model.repos=[ "logseq_db_A"; "logseq_db_Demo" ]};
  check "already_exists" (Graphs_ops.already_exists "A");
  (* frontend.handler.repo-test/graph-already-exists-trims-input-name *)
  check "already_exists trims input" (Graphs_ops.already_exists "  A  ");
  check "already_exists no" (not (Graphs_ops.already_exists "B"));
  check "removable demo multi" (Graphs_ops.removable "logseq_db_Demo");
  model_stub := {saved with Model.repos=[ "logseq_db_Demo" ]};
  check "removable demo single" (not (Graphs_ops.removable "logseq_db_Demo"));
  check "removable normal" (Graphs_ops.removable "logseq_db_A");
  model_stub := saved

(* frontend.handler.events.rtc-error-test: E2EE password failures are
   recognized through direct error codes and nested worker causes, while
   unrelated download failures keep their generic handling. *)
let test_rtc_error () =
  let error inner = Wire.Tagged ("error", inner) in
  let coded code =
    error (Wire.Map [ Wire.kw "code", Wire.Keyword code ])
  in
  check "RTC errors recognize an invalid E2EE password code"
    (Rtc_error.report (coded "db-sync/invalid-e2ee-password"));
  let nested =
    error
      (Wire.Map
         [ ( Wire.kw "error"
           , Wire.Map [ Wire.kw "message", Wire.String "decrypt-aes-key" ] ) ])
  in
  check "RTC errors recognize a nested E2EE decrypt failure"
    (Rtc_error.report nested);
  let unrelated =
    error
      (Wire.Map [ Wire.kw "error-message", Wire.String "snapshot download failed" ])
  in
  check "RTC errors ignore unrelated download failures"
    (not (Rtc_error.report unrelated))

let test_zip_asset_exclusions ~finish =
  let allowed = Graphs_ops.zip_asset_filter
      (Wire.Map [Wire.kw "excluded-assets", Wire.Array [Wire.String "deleted.png"]]) in
  check "ZIP omits only the recorded asset, preserving imported and nested plugin files"
    (not (allowed "assets/deleted.png") && allowed "assets/deleted.jpg"
     && allowed "assets/boards/deleted.png" && allowed "assets/imported.png");
  let restored = Graphs_ops.zip_asset_filter
      (Wire.Map [Wire.kw "excluded-assets", Wire.Array []]) in
  check "ZIP includes restored assets" (restored "assets/deleted.png");
  finish ()

(* frontend.handler.graph-test/resolve-startup-repo — startup selection is a
   stable navigation guard: deep links win, then this tab's graph, then the
   persisted current graph, then the first registered graph. *)
let test_startup_graph_resolution ~finish =
  let open Promise_ext in
  let first = "logseq_db_boot-test-first"
  and tab = "logseq_db_boot-test-tab"
  and current = "logseq_db_boot-test-current"
  and url = "logseq_db_boot-test-url"
  and source = "logseq_db_boot-test-source"
  and work = "logseq_db_boot-test-work"
  and prefixed = "logseq_db_LOGSEQ_DB_Work"
  and unicode = "logseq_db_" ^ {js|Équipe|js} in
  let repos = [ first; tab; current; url; source; work; prefixed; unicode ] in
  let url_uuid = "11111111-1111-1111-1111-111111111111"
  and shared_uuid = "22222222-2222-4222-8222-222222222222"
  and tab_uuid = "33333333-3333-4333-8333-333333333333" in
  let previous_hash = Ui_services.nav_hash ()
  and previous_tab_repo = Ui_services.session_get "ls-tab-repo"
  and previous_tab_graph_id = Ui_services.session_get "ls-tab-graph-id"
  and previous_last_repo = Ui_services.storage_get "ls-last-repo" in
  let restore_session key = function
    | Some value -> Ui_services.session_set key value
    | None -> Ui_services.session_set key ""
  in
  let restore_storage key = function
    | Some value -> Ui_services.storage_set key value
    | None -> Ui_services.storage_remove key
  in
  let clear () =
    Ui_services.session_set "ls-tab-repo" "";
    Ui_services.session_set "ls-tab-graph-id" "";
    Ui_services.storage_remove "ls-last-repo";
    Ui_services.nav_set_hash "#/"
  in
  let run_case (name, expected, setup, expected_failure) =
    clear ();
    setup ();
    let* selected = Boot.pick_graph repos in
    if expected_failure then xfail name (selected = expected)
    else check name (selected = expected);
    Js.Promise.resolve ()
  in
  let rec sequence cases =
    match cases with
    | [] ->
        Ui_services.nav_set_hash previous_hash;
        restore_session "ls-tab-repo" previous_tab_repo;
        restore_session "ls-tab-graph-id" previous_tab_graph_id;
        restore_storage "ls-last-repo" previous_last_repo;
        List.iter Graphs_meta.drop [ first; tab; current; url; source; work; prefixed; unicode ];
        finish ();
        Js.Promise.resolve ()
    | case :: rest ->
        let* () = run_case case in
        sequence rest
  in
  ignore
    (sequence
       [ ( "startup resolution prefers this tab's repo over the persisted graph"
         , tab
         , (fun () ->
             Ui_services.session_set "ls-tab-repo" tab;
             Ui_services.storage_set "ls-last-repo" current)
         , false )
       ; ( "startup resolution resolves a tab graph id through graph metadata"
         , tab
         , (fun () ->
             Graphs_meta.remember_uuid tab tab_uuid;
             Ui_services.session_set "ls-tab-graph-id" tab_uuid)
         , false )
       ; ( "startup resolution prefers a graph-id deep link over the tab graph"
         , url
         , (fun () ->
             Graphs_meta.remember_uuid url url_uuid;
             Ui_services.session_set "ls-tab-repo" tab;
             Ui_services.nav_set_hash ("#/page/Home?graph-id=" ^ url_uuid))
         , false )
       ; ( "startup resolution keeps the tab copy when graphs share a graph id"
         , tab
         , (fun () ->
             Graphs_meta.remember_uuid tab shared_uuid;
             Graphs_meta.remember_uuid source shared_uuid;
             Ui_services.session_set "ls-tab-repo" tab;
             Ui_services.nav_set_hash ("#/page/Home?graph-id=" ^ shared_uuid))
         , false )
       ; ( "startup resolution ignores an unknown graph id and uses the persisted graph"
         , current
         , (fun () ->
             Ui_services.storage_set "ls-last-repo" current;
             Ui_services.nav_set_hash "#/page/Home?graph-id=99999999-9999-4999-8999-999999999999")
         , false )
       ; ( "startup resolution skips a missing tab repo before the persisted graph"
         , current
         , (fun () ->
             Ui_services.session_set "ls-tab-repo" "logseq_db_boot-test-missing";
             Ui_services.storage_set "ls-last-repo" current)
         , false )
       ; ( "startup resolution skips a stale persisted repo before the first graph"
         , first
         , (fun () -> Ui_services.storage_set "ls-last-repo" "logseq_db_boot-test-deleted")
         , false )
       ; ( "startup resolution accepts legacy graph-name deep links"
         , work
         , (fun () -> Ui_services.nav_set_hash "#/page/Home?graph=boot-test-work")
         , false )
       ; ( "startup resolution preserves names that only share the database prefix case-insensitively"
         , prefixed
         , (fun () -> Ui_services.nav_set_hash "#/page/Home?graph=logseq_db_LOGSEQ_DB_Work")
         , false )
       ; ( "startup resolution matches legacy graph names with Unicode casing"
         , unicode
         , (fun () -> Ui_services.nav_set_hash ("#/page/Home?graph=" ^ {js|équipe|js}))
         , false ) ])

(* frontend.handler.graph-test: graph creation trims and lowercases the
   user-entered short name, passes creation/opening intent explicitly to the
   worker, and opening a graph remembers both the tab-scoped and persistent
   graph selections plus the worker graph uuid. *)
let test_graph_creation_and_open ~finish =
  let open Promise_ext in
  let first = "logseq_db_Lifecycle Create"
  and imported = "logseq_db_Lifecycle Import"
  and uuid = "44444444-4444-4444-8444-444444444444" in
  let previous_worker = !Runtime.worker
  and previous_hash = Ui_services.nav_hash ()
  and previous_tab_repo = Ui_services.session_get "ls-tab-repo"
  and previous_tab_graph_id = Ui_services.session_get "ls-tab-graph-id"
  and previous_last_repo = Ui_services.storage_get "ls-last-repo"
  and previous_graph_uuid = !Runtime.current_graph_uuid
  and previous_standalone = !Quick_add_state.standalone in
  let restore_session key = function
    | Some value -> Ui_services.session_set key value
    | None -> Ui_services.session_set key ""
  in
  let restore_storage key = function
    | Some value -> Ui_services.storage_set key value
    | None -> Ui_services.storage_remove key
  in
  let restore () =
    Ui_services.nav_set_hash previous_hash;
    restore_session "ls-tab-repo" previous_tab_repo;
    restore_session "ls-tab-graph-id" previous_tab_graph_id;
    restore_storage "ls-last-repo" previous_last_repo;
    Runtime.current_graph_uuid := previous_graph_uuid;
    Quick_add_state.standalone := previous_standalone;
    Runtime.worker := previous_worker;
    Graphs_meta.drop first;
    Graphs_meta.drop imported;
    finish ()
  in
  let calls = ref [] in
  ignore
    (Fake_worker.install (fun name args ->
         calls := !calls @ [ (name, args) ];
         (match name with
          | "thread-api/get-graph-uuid" -> Wire.Uuid uuid
          | _ -> Wire.Nil)));
  ignore
    ((let* created = Graph.create_graph ~remote:true "  Lifecycle Create  " in
      check "Graph creation trims whitespace without changing the entered name"
        (created = first);
      let* created_import =
        Graph.create_graph ~background:true ~create_only:true ~import_type:"file-graph" "Lifecycle Import"
      in
      check "Background import creation returns its normalized graph name"
        (created_import = imported);
      let creations =
        List.filter_map
          (fun (name, args) ->
            match name, args with
            | "thread-api/create-or-open-db", [ Wire.String repo; options ] ->
                Some (repo, options)
            | _ -> None)
          !calls
      in
      (match creations with
       | [ (repo1, opts1); (repo2, opts2) ] ->
           check "Graph creation passes the normalized names to the worker"
             (repo1 = first && repo2 = imported);
           check "Interactive creation carries default config and remote intent"
             (Wire.get opts1 "config" = Some (Wire.String Graph.default_config)
              && Wire.get opts1 "creating-remote-graph?" = Some (Wire.Bool true)
              && Wire.get opts1 "background?" = None
              && Wire.get opts1 "create-only?" = None);
           check "Interactive creation records the application revision as graph-git-sha"
             (match Wire.get opts1 "graph-git-sha" with
              | Some (Wire.String sha) -> sha <> ""
              | _ -> false);
           check "File import creation carries create-only intent"
             (Wire.get opts2 "creating-remote-graph?" = None
              && Wire.get opts2 "create-only?" = Some (Wire.Bool true));
           check "File import creation marks the graph as a file-graph import"
             (Wire.get opts2 "import-type" = Some (Wire.Keyword "file-graph"))
       | _ -> check "Graph creation invokes the worker once per graph" false);
      Ui_services.session_set "ls-tab-repo" "";
      Ui_services.session_set "ls-tab-graph-id" "";
      Ui_services.storage_remove "ls-last-repo";
      Ui_services.nav_set_hash "#/";
      Quick_add_state.standalone := false;
      Runtime.hooks.on_graph_opened first;
      cmds_after 15 (fun () ->
        check "Opening a graph remembers the tab repo"
          (Ui_services.session_get "ls-tab-repo" = Some first);
        check "Opening a graph remembers the persistent graph"
          (Ui_services.storage_get "ls-last-repo" = Some first);
        check "Opening a graph remembers the worker graph uuid"
          (Ui_services.session_get "ls-tab-graph-id" = Some uuid
           && Graphs_meta.uuid_of first = Some uuid
           && !Runtime.current_graph_uuid = Some uuid);
        restore ());
      Js.Promise.resolve ())
     |> Js.Promise.catch (fun error ->
          Ui_services.log_error ("graph creation lifecycle test failed", error);
          restore ();
          Js.Promise.resolve ()))

(* frontend.handler.repo-config-test restore cases: reading graph config
   goes through the worker file endpoint, and a missing or malformed file
   falls back to usable defaults instead of breaking startup/settings. *)
let test_repo_config_restore_fallback ~finish =
  let open Promise_ext in
  let previous_worker = !Runtime.worker in
  let file_content = ref (Wire.String "{:ui/show-brackets? false}") in
  let calls = ref [] in
  let restore () =
    Runtime.worker := previous_worker;
    Sdk_config.set_global_config (Wire.Map []);
    finish ()
  in
  ignore
    (Fake_worker.install (fun name args ->
         calls := !calls @ [ name, args ];
         match name with
         | "thread-api/get-file-content" -> !file_content
         | _ -> Wire.Nil));
  let bool_value key config = Wire.get config key in
  ignore
    ((let* valid = Sdk_config.read_config "logseq_db_repo_config_restore" in
      check "Repo config restore reads config.edn through the worker"
        (List.exists
           (fun (name, args) ->
             name = "thread-api/get-file-content"
             && args = [ Wire.String "logseq_db_repo_config_restore"
                       ; Wire.String Sdk_config.config_path ])
           !calls);
      check "Repo config restore uses the persisted setting"
        (bool_value "ui/show-brackets?" valid = Some (Wire.Bool false));
      file_content := Wire.Nil;
      let* missing = Sdk_config.read_config "logseq_db_repo_config_restore" in
      check "A missing repo config still provides default settings"
        (bool_value "feature/enable-search-remove-accents?" missing
         = Some (Wire.Bool true));
      file_content := Wire.String "{:ui/show-brackets?";
      let* invalid = Sdk_config.read_config "logseq_db_repo_config_restore" in
      check "A malformed repo config falls back to default settings"
        (bool_value "feature/enable-search-remove-accents?" invalid
         = Some (Wire.Bool true));
      restore ();
      Js.Promise.resolve ())
     |> Js.Promise.catch (fun error ->
          check "repo config restore completed" false;
          Ui_services.log_error ("repo config restore test failed", error);
          restore ();
          Js.Promise.resolve ()))

(* frontend.handler.config-test/set-config-reads-current-config-through-worker-test,
   set-config-recreates-missing-config-edn-test, and
   set-config-repairs-invalid-config-edn-test. LUI persists file entities through
   thread-api/transact instead of master's save-file!, but the recovery contract
   is the same: a settings write must not be locked by a missing or malformed
   config.edn. *)
let test_config_mutation_recovery ~finish =
  let open Promise_ext in
  let previous_worker = !Runtime.worker in
  let restore () =
    Runtime.worker := previous_worker;
    finish ()
  in
  let file_content = ref (Wire.String "{:ui/show-brackets? false}") in
  let calls = ref [] in
  let writes = ref [] in
  let reject = ref false in
  ignore
    (Fake_worker.install (fun name args ->
         calls := !calls @ [ name, args ];
         match name, args with
         | "thread-api/get-file-content", _ -> !file_content
         | "thread-api/transact", [ Wire.String _; Wire.Array files; _; _ ] ->
             let batch = List.map (fun file ->
               Option.get (Wire.map_get_string file "file/path"),
               Option.get (Wire.map_get_string file "file/content")) files in
             writes := batch :: !writes;
             if !reject then Wire.Tagged ("error", Wire.String "Write failed")
             else (
               file_content := Wire.String (List.assoc Sdk_config.config_path batch);
               Wire.Nil)
         | _ -> Wire.Nil));
  let transacted_contents () =
    List.concat !writes |> List.filter_map (fun (path, text) ->
      if path = Sdk_config.config_path then Some text else None)
  in
  let write_key repo key value =
    Sdk_config.mutate_config repo (fun cfg ->
        let key_wire = Wire.kw key in
        let entries =
          match cfg with Wire.Map entries -> entries | _ -> []
        in
        let kept =
          List.filter (fun (existing, _) -> existing <> key_wire) entries
        in
        Wire.Map (kept @ [ key_wire, Wire.Bool value ]))
  in
  let write_brackets repo value = write_key repo "ui/show-brackets?" value in
  let contains needle text = Str_util.contains text needle in
  ignore
    ((let* () = write_brackets "logseq_db_config_valid" true in
      check "Config mutation reads the current config through the worker"
        (List.exists
           (fun (name, args) ->
             name = "thread-api/get-file-content"
             && args = [ Wire.String "logseq_db_config_valid"
                       ; Wire.String Sdk_config.config_path ])
           !calls);
      check "Config mutation preserves and updates the current config entry"
        (!writes = [[Sdk_config.config_path, "{:ui/show-brackets? true}"]]);
      writes := [];
      file_content := Wire.Nil;
      let* () = write_brackets "logseq_db_config_missing" false in
      let missing_content = String.concat "
" (transacted_contents ()) in
      check "A missing config file is recreated with the requested setting"
        (contains ":ui/show-brackets? false" missing_content);
      check "A missing config file is recreated from the default config"
        (contains ":meta/version 1" missing_content);
      writes := [];
      let check_repair source =
        writes := [];
        file_content := Wire.String source;
        let* () = write_brackets "logseq_db_config_invalid" false in
        let backup = match !writes with
          | [[(path, original); (config, repaired)]]
            when config = Sdk_config.config_path && path <> config && original = source
                 && contains ":ui/show-brackets? false" repaired && contains ":meta/version 1" repaired
                 && Wire.map_get_int (Edn.parse_exact repaired) "start-of-week" = Some 6 ->
              Some path
          | _ -> None in
        check "A single transaction backs up the exact source before repairing config"
          (Option.is_some backup);
        Js.Promise.resolve backup in
      let broken = "{; preserve this comment\r\n :preferred-format :markdown :ui/show-brackets?" in
      let* first_backup = check_repair broken in
      let* second_backup = check_repair "{:a 1 :a 2}" in
      check "Successive config repairs retain distinct backups" (first_backup <> second_backup);
      writes := [];
      file_content := Wire.String broken;
      reject := true;
      let* failed =
        (let* () = write_brackets "logseq_db_config_invalid" true in Js.Promise.resolve false)
        |> Js.Promise.catch (fun _ -> Js.Promise.resolve true) in
      reject := false;
      check "A failed transaction leaves the original file intact without a repair-only retry"
        (failed && !file_content = Wire.String broken && List.length !writes = 1);
      writes := [];
      file_content := Wire.String "{}";
      let first = write_key "logseq_db_config_overlap" "ui/enable-tooltip?" true in
      let second = write_key "logseq_db_config_overlap" "ui/show-brackets?" false in
      let* () = first in
      let* () = second in
      let final_content =
        match !file_content with Wire.String text -> text | _ -> ""
      in
      check "Overlapping config mutations preserve both settings"
        (contains ":ui/enable-tooltip? true" final_content
         && contains ":ui/show-brackets? false" final_content
         && List.length (transacted_contents ()) = 2);
      restore ();
      Js.Promise.resolve ())
     |> Js.Promise.catch (fun error ->
          check "config mutation recovery completed" false;
          Ui_services.log_error ("config mutation recovery test failed", error);
          restore ();
          Js.Promise.resolve ()))

let test_boot () =
  Array.iter (fun (key, value) ->
    check ("English UI text follows the canonical dictionary: " ^ key)
      (I18n.en_text key = Platform.decode_utf8_bytes value)) Dicts_gen.en;
  let previous = !model_stub in
  Fun.protect ~finally:(fun () -> model_stub:=previous) (fun () ->
    List.iteri (fun start_of_week expected ->
      model_stub:={previous with Model.graph_config=Wire.Map [Wire.kw "start-of-week",Wire.Int start_of_week]};
      eqi "Graph calendar settings use the reference Monday-based numbering"
        expected (Sdk_config.calendar_week_starts_on ())) [1;2;3;4;5;6;0];
    List.iter (fun invalid ->
      model_stub:={previous with Model.graph_config=Wire.Map [Wire.kw "start-of-week",invalid]};
      check "Invalid configured weekdays cannot silently become Sunday"
        (try ignore (Sdk_config.calendar_week_starts_on ());false with Invalid_argument _ -> true))
      [Wire.Int (-1);Wire.Int 7;Wire.Float 0.;Wire.String "0"];
    model_stub:={previous with Model.graph_config=Wire.Map []};
    eqi "An unset calendar preference starts on Sunday" 0 (Sdk_config.calendar_week_starts_on ());
    (* frontend.handler.common.config-edn-test: config content validation
       accepts valid maps and rejects non-map, malformed, schema-invalid and
       duplicate-key inputs at the validation boundary. *)
    check "config validation accepts a valid map"
      (match Sdk_config.validate_config_content "{:macros {}}" with
       | Wire.Map _ -> true
       | _ -> false);
    check "config validation rejects a non-map document"
      (try ignore (Sdk_config.validate_config_content ":export/bullet-indentation :two-spaces"); false
       with Invalid_argument _ -> true);
    check "config validation rejects malformed EDN"
      (try ignore (Sdk_config.validate_config_content "{:macros"); false
       with Edn.Parse_error _ -> true);
    check "config validation rejects schema-invalid values"
      (try ignore (Sdk_config.validate_config_content "{:start-of-week 7}"); false
       with Invalid_argument _ | Sdk_config.Config_schema_error _ -> true);
    check "config validation rejects duplicate keys"
      (try ignore (Sdk_config.validate_config_content "{:start-of-week 5\n:start-of-week 6}"); false
       with Sdk_config.Config_duplicate_key key -> key = ":start-of-week"));
  eqs "unquote" "x" (Platform.storage_unquote "\"x\"");
  eqs "unquote bare" "x" (Platform.storage_unquote "x");
  eqs "unquote empty" "" (Platform.storage_unquote "\"\"");
  eqs "unquote single" "\"" (Platform.storage_unquote "\"")

(* ---- update: Toast_dismiss_key + confirm reset on navigate ---- *)

let test_update3 () =
  let keyed k =
    { Model.toast_id = 0; toast_text = "t"; toast_kind = "info"
    ; toast_key = k; toast_code = None; toast_duration = None }
  in
  let m =
    Update.update Model.initial (Action.Toast_push (keyed (Some "k1")))
    |> fun m -> Update.update m (Action.Toast_push (keyed (Some "k2")))
    |> fun m -> Update.update m (Action.Toast_push (keyed None))
  in
  let m1 = Update.update m (Action.Toast_dismiss_key "k2") in
  check "dismiss_key removes only that key"
    (List.length m1.Model.toasts = 2
    && not
         (List.exists
            (fun t -> t.Model.toast_key = Some "k2")
            m1.Model.toasts)
    && List.exists
         (fun t -> t.Model.toast_key = Some "k1")
         m1.Model.toasts);
  (* sdk close_msg with an unknown key clears nothing *)
  let m2 = Update.update m (Action.Toast_dismiss_key "absent") in
  check "dismiss_key unknown keeps all"
    (List.length m2.Model.toasts = 3);
  (* Navigate_to resets page-local UI state *)
  let dirty =
    { Model.initial with
      Model.page_menu = Some (1., 2., 3., false, None) }
  in
  check "navigate clears page_menu"
    ((Update.update dirty (Action.Navigate_to Model.All_pages))
       .Model.page_menu
     = None)

(* ---- runtime: nav_hash / nav mark / after_page_load ---- *)

let test_runtime_nav () =
  eqs "Export names strip leading separators and replace unsafe characters"
    "user_graph_work_db" (Exporter.export_name {|/\user/graph:work\db|});
  check "Cloud page and block links use web URLs"
    (Page_ops.cloud_graph ~sync_server:None "graph-id");
  check "Local UUIDs use desktop links"
    (not (Page_ops.cloud_graph ~sync_server:None "00000000-1234-4567-8901-000000000001"));
  check "Self-hosted graphs use desktop links"
    (not (Page_ops.cloud_graph ~sync_server:(Some "https://example.org") "graph-id"));
  (* frontend.handler.page-test/copy-page-url cases: cloud graph ids produce
     web links, while missing, local and self-hosted ids produce desktop links. *)
  let previous_model = !Runtime.read_model
  and previous_uuid = !Runtime.current_graph_uuid
  and previous_sync_server = Ui_services.storage_get "sync-server-url" in
  Fun.protect
    ~finally:(fun () ->
      Runtime.read_model := previous_model;
      Runtime.current_graph_uuid := previous_uuid;
      (match previous_sync_server with
       | Some value -> Ui_services.storage_set "sync-server-url" value
       | None -> Ui_services.storage_remove "sync-server-url"))
    (fun () ->
      let uuid = "33333333-3333-3333-3333-333333333333" in
      Runtime.read_model := (fun () -> { Model.initial with repo = Some "logseq_db_work" });
      Ui_services.storage_remove "sync-server-url";
      Runtime.current_graph_uuid := Some "remote-graph-uuid";
      Page_ops.copy_url (Some uuid);
      eqs "copy page URL uses the cloud web URL"
        ("https://app.logseq.com/#/page/" ^ uuid ^ "?graph-id=remote-graph-uuid")
        (test_clipboard_text ());
      Runtime.current_graph_uuid := None;
      Page_ops.copy_url (Some uuid);
      eqs "copy page URL falls back to a desktop URL without a graph id"
        ("logseq://graph/work?block-id=" ^ uuid)
        (test_clipboard_text ());
      Runtime.current_graph_uuid := Some "00000000-b7a0-4824-9d31-60fdbf37d922";
      Page_ops.copy_url (Some uuid);
      eqs "copy page URL uses a desktop URL for a local graph id"
        ("logseq://graph/work?block-id=" ^ uuid)
        (test_clipboard_text ());
      Runtime.current_graph_uuid := Some "remote-graph-uuid";
      Ui_services.storage_set "sync-server-url" "https://sync.example.com";
      Page_ops.copy_url (Some uuid);
      eqs "copy page URL uses a desktop URL for self-hosted sync"
        ("logseq://graph/work?block-id=" ^ uuid)
        (test_clipboard_text ()));
  let saved_uuid = !Runtime.current_graph_uuid in
  Runtime.current_graph_uuid := None;
  eqs "nav_hash no uuid" "#/page/u" (Runtime.nav_hash "#/page/u");
  Runtime.current_graph_uuid := Some "g-uuid";
  eqs "nav_hash appends graph-id" "#/page/u?graph-id=g-uuid"
    (Runtime.nav_hash "#/page/u");
  Runtime.current_graph_uuid := Some "";
  eqs "nav_hash empty uuid skipped" "#/page/u"
    (Runtime.nav_hash "#/page/u");
  Runtime.current_graph_uuid := saved_uuid;
  (* mark_nav/take_nav_mark is a consume-once flag *)
  Runtime.mark_nav ();
  check "take_nav_mark first" (Runtime.take_nav_mark ());
  check "take_nav_mark consumed" (not (Runtime.take_nav_mark ()));
  (* on_page_loaded arms the one-shot; cleared afterwards so no state
     leaks into later tests *)
  Runtime.on_page_loaded "u1" (fun () -> ());
  (match !Runtime.after_page_load with
   | Some (want, _) -> check "after_page_load armed" (want = "u1")
   | None -> check "after_page_load armed" false);
  Runtime.after_page_load := None

(* ---- views: pinned columns ---- *)

let test_views_pinned () =
  let ent =
    wmap
      [ "block/uuid", Wire.Uuid "v1"
      ; "logseq.property.table/pinned-columns"
      , Wire.List
          [ Wire.Keyword "user/rating"
          ; wmap [ "db/ident", Wire.Keyword "p/via-map" ]
          ; Wire.String "dropped/string" ] ]
  in
  (match Views_wire.decode_view_ent ent with
   | Some v ->
       check "vpinned decodes idents only"
         (v.Views_wire.vpinned = [ "user/rating"; "p/via-map" ])
   | None -> check "vpinned decodes idents only" false);
  let inst = mk_view_inst "x" in
  (match Views_wire.decode_view_ent ent with
   | Some v ->
       Views_state.update inst (fun s -> Views_state.apply_view_entity s v)
   | None -> check "pinned applied" false);
  let col id =
    { Views_state.c_id = id; c_name = ""; c_type = "default"
    ; c_prop = None; c_disable_hide = false; c_many = false }
  in
  (* select/id are always pinned, the rest come from inst.pinned *)
  check "is_pinned select/id always"
    (Views_table.is_pinned (vget inst) (col "select")
    && Views_table.is_pinned (vget inst) (col "id"));
  check "is_pinned member"
    (Views_table.is_pinned (vget inst) (col "user/rating"));
  check "is_pinned non-member"
    (not (Views_table.is_pinned (vget inst) (col "p/other")))

(* ---- edn/wire edge cases ---- *)

let test_edn3 () =
  check "parse empty -> Nil" (Edn.parse "" = Wire.Nil);
  check "parse first form only" (Edn.parse "1 2" = Wire.Int 1);
  (try
     ignore (Edn.parse "{");
     check "unclosed map raises" false
   with Edn.Parse_error _ -> check "unclosed map raises" true);
  (try
     ignore (Edn.parse "]");
     check "stray close raises" false
   with Edn.Parse_error _ -> check "stray close raises" true);
  (* whitespace-only input parses to Nil too *)
  check "parse whitespace" (Edn.parse "  , " = Wire.Nil);
  (* get matches Keyword/String/Symbol keys by name; first wins *)
  let m =
    Wire.Map
      [ (Wire.String "k", Wire.Int 1); (Wire.Symbol "s", Wire.Int 2)
      ; (Wire.kw "k", Wire.Int 9) ]
  in
  check "get string key" (Wire.get m "k" = Some (Wire.Int 1));
  check "get symbol key" (Wire.get m "s" = Some (Wire.Int 2));
  check "as_uuid string" (Wire.as_uuid (Wire.String "u") = Some "u");
  check "as_uuid uuid" (Wire.as_uuid (Wire.Uuid "v") = Some "v");
  check "as_uuid non-string" (Wire.as_uuid (Wire.Int 1) = None);
  check "as_bool" (Wire.as_bool (Wire.Bool true) = Some true);
  check "as_bool non-bool" (Wire.as_bool (Wire.Int 1) = None);
  check "as_int int64" (Wire.as_int (Wire.Int64 7L) = Some 7)

(* ---- block_parse edges ---- *)

(* frontend.handler.editor-test/extract-nearest-link-from-text-test: caret
   link extraction recognizes page refs, tags, block refs, bare URLs and
   markdown/org links. *)
let test_editor_nearest_link () =
  let open Editor_keys in
  check "nearest link finds the first page ref"
    (link_at_caret "[[page1]] [[page2]]" 0 = Some (`Page "page1"));
  check "nearest link finds the second page ref"
    (link_at_caret "[[page1]] [[page2]]" 10 = Some (`Page "page2"));
  check "nearest link finds a tag"
    (link_at_caret "#tag [[page1]]" 3 = Some (`Page "tag"));
  check "nearest link finds a bare URL"
    (link_at_caret "https://github.com/logseq/logseq is #awesome :)" 0
     = Some (`Url "https://github.com/logseq/logseq"));
  check "nearest link finds a markdown URL"
    (link_at_caret "[logseq](https://github.com/logseq/logseq) is #awesome :)" 0
     = Some (`Url "https://github.com/logseq/logseq"));
  check "nearest link finds an org URL"
    (link_at_caret "[[https://github.com/logseq/logseq][logseq]] is #awesome :)" 0
     = Some (`Url "https://github.com/logseq/logseq"))

let test_block_parse3 () =
  (* only whitespace/brackets/parens/# delimit a bare tag name — a
     trailing '.' stays part of the name *)
  check "tag trailing dot kept"
    (Block_parse.scan_tok "#tag." 0 = Some (`Tag, "tag.", 5));
  check "hash at end is none"
    (Block_parse.scan_tok "x #" 2 = None);
  check "tag stops at bracket"
    (Block_parse.scan_tok "#a]b" 0 = Some (`Tag, "a", 2));
  check "tag empty name"
    (Block_parse.scan_tok "#[x" 0 = None);
  (* an unclosed [[ stays literal text, no refs *)
  let t', refs, _, _ = Block_parse.parse_title "see [[unclosed" in
  check "unclosed page literal" (t' = "see [[unclosed" && refs = []);
  (* a '#' mid-word still opens a hash ref — no boundary
     requirement; the title stays literal and nothing lands in tags *)
  let t2, refs2, tags2, _ = Block_parse.parse_title "a#b" in
  check "mid-word tag"
    (t2 = "a#b" && List.length refs2 = 1 && List.length tags2 = 0)

(* ---- title_refs edges ---- *)

let test_title_refs3 () =
  (* scan_title trims [[ name ]] and drops empties *)
  check "scan trims + drops empty"
    (Title_refs.scan_title "[[ P ]] [[ ]] x" = ([ "P" ], [], []));
  check "scan hash at end"
    (Title_refs.scan_title "x #" = ([], [], []));
  check "scan unclosed ignored"
    (Title_refs.scan_title "a [[oops" = ([], [], []));
  (* tag_name_at picks the longest matching name *)
  let resolved =
    [ { Title_refs.name = "y"; uuid = "u1"; is_tag = true
      ; is_hash = true; fresh = true; entity = Wire.Nil }
    ; { Title_refs.name = "yard"; uuid = "u2"; is_tag = true
      ; is_hash = true; fresh = true; entity = Wire.Nil } ]
  in
  check "tag_name_at longest match"
    (Title_refs.tag_name_at "#yard" 1 resolved
     = Some (List.nth resolved 1));
  (* unresolved names stay literal *)
  eqs "rewrite unresolved kept" "a [[X]] #q"
    (Title_refs.rewrite_title "a [[X]] #q" []);
  (* ## is a heading marker, not a tag rewrite *)
  eqs "rewrite ## untouched" "##h"
    (Title_refs.rewrite_title "##h"
       [ { Title_refs.name = "h"; uuid = "u"; is_tag = true
         ; is_hash = true; fresh = true; entity = Wire.Nil } ]);
  (* tag at end of string counts as a boundary *)
  eqs "rewrite tag at eos" "see #[[u1]]"
    (Title_refs.rewrite_title "see #y" resolved)

(* ---- editor_actions: selection membership and document order ---- *)

let test_block_source_remount () =
  let module S = Editor_state in
  let sources = !(S.extra_sources) in
  Fun.protect ~finally:(fun () -> S.extra_sources := sources) (fun () ->
    let scope = "property-source-remount" and uuid = "property-value" in
    let old = S.register_block_source ~scope ~kind:S.Field_editor (fun () -> [block uuid "Before"]) in
    let live = S.register_block_source ~scope ~kind:S.Field_editor (fun () -> [block uuid "After"]) in
    old ();
    check "Property source survives retirement of its previous view"
      (Option.map (fun b -> b.Model.block_title) (S.find uuid) = Some "After"
       && List.map (fun b -> b.Model.block_title) (S.blocks_in_scope scope) = ["After"]);
    live ();
    check "Retiring the live property source releases its block" (S.find uuid = None))

let test_selected_uuids () =
  let module S = Editor_state in
  let saved_model = !model_stub in
  let saved_state = !(S.st) and saved_sources = !(S.extra_sources) in
  set_page (Some (page [ block "a" "A"; block "b" "B" ]));
  check "selected_uuids empty sel"
    (Editor_actions.selected_uuids () = []);
  let sched = Signal.scheduler () in
  let tree =
    [ { (block ~children:[block "a" "Hidden"] "z" "Parent") with
        Model.block_default_collapsed = true }
    ; block "m" "Last" ]
  in
  let p = page tree in
  S.extra_sources := [S.make_block_source ~scope:"selection-side" ~kind:S.Outliner (fun () -> tree)];
  List.iter (fun (label, model, scope, expected) ->
      model_stub := model;
      S.st := Some (Signal.state sched
        { S.initial with selected = S.String_set.of_list (List.rev expected)
        ; selection_scope = scope });
      check ("selected_uuids document order: " ^ label)
        (Editor_actions.selected_uuids () = expected))
    [ "page title and collapsed descendants",
      { Model.initial with route_page = Some p }, "main", ["p"; "z"; "a"; "m"]
    ; "collapsed descendant without title",
      { Model.initial with route_page = Some p }, "main", ["z"; "a"; "m"]
    ; "co-mounted scope", Model.initial, "selection-side", ["z"; "a"; "m"]
    ; "journal titles before their own blocks",
      { Model.initial with journals = [p; { (page [block "b" "Second"]) with
          page_uuid = Some "q" }] }, "main", ["p"; "z"; "a"; "m"; "q"; "b"] ];
  S.st := Some (Signal.state sched
    { S.initial with selected = S.String_set.of_list ["unloaded"; "z"] });
  model_stub := { Model.initial with route_page = Some p };
  check "selected_uuids retains unresolved membership during reload"
    (S.String_set.equal (S.String_set.of_list (Editor_actions.selected_uuids ()))
       (S.selected ()));
  S.st := saved_state;
  S.extra_sources := saved_sources;
  model_stub := saved_model

let test_scoped_keyboard_selection () =
  let module S = Editor_state in
  let module A = Editor_actions in
  let saved_model = !model_stub in
  let saved_state = !(S.st) and saved_sources = !(S.extra_sources) in
  Fun.protect ~finally:(fun () ->
    model_stub := saved_model; S.st := saved_state; S.extra_sources := saved_sources)
    (fun () ->
      let journal uuid blocks = { (page blocks) with Model.page_uuid = Some uuid } in
      model_stub := { Model.initial with route = Model.Journals; journals =
        [journal "today" [block "a" "First"]; journal "empty" [];
         journal "older" [block "b" "Last"]] };
      S.st := Some (Signal.state (Signal.scheduler ()) S.initial);
      let full = !model_stub in
      model_stub := {full with journals = [journal "today" []; journal "older" [block "b" "Last"]]};
      A.move_selection_focus false;
      check "Down starts on the first empty journal without creating a block"
        ((S.value ()).selected_footer = Some "today" && A.selected_uuids () = []);
      A.move_selection_focus false;
      check "Down from the empty journal reaches the next journal"
        (A.selected_uuids () = ["b"] && (S.value ()).selected_footer = None);
      model_stub := full;
      A.select_single_in ~scope:"main" "a";
      List.iter (fun (up, blocks, footer) ->
        A.move_selection_focus up;
        check "Vertical navigation stops at the empty journal in both directions"
          (A.selected_uuids () = blocks && (S.value ()).selected_footer = footer))
        [false, [], Some "empty"; false, ["b"], None;
         true, [], Some "empty"; true, ["a"], None];
      let scope = "keyboard-sidebar" in
      let tree = [block ~children:[block "c1" "First child"; block "c2" "Last child"]
          "parent" "Parent"; block "sibling" "Next sibling"] in
      model_stub := { Model.initial with route_page = Some
        (page [block "parent" "Main occurrence"; block "main-only" "Main tail"]) };
      S.extra_sources := [S.make_block_source ~scope ~kind:S.Outliner (fun () -> tree)];
      let reset selected anchor =
        S.st := Some (Signal.state (Signal.scheduler ())
          { S.initial with selection_scope = scope;
            selected = S.String_set.of_list selected; anchor }) in
      let expect label expected =
        check label (A.selected_uuids () = expected && S.selection_scope () = scope) in
      reset [] None;
      A.move_selection_focus true;
      expect "Empty Up selects the last block in the owning projection" ["sibling"];
      reset [] None;
      A.move_selection_focus false;
      expect "Empty Down selects the first occurrence in the owning projection" ["parent"];
      (* Start from an explicit endpoint so the range assertion remains useful
         even when empty-selection navigation itself regresses. *)
      reset ["parent"] (Some "parent");
      List.iter (fun (up, expected) ->
        A.extend_selection up;
        expect "Keyboard range grows past a subtree and reverses by its explicit endpoint" expected)
        [false, ["parent"; "sibling"]; true, ["parent"];
         false, ["parent"; "sibling"]];
      reset ["sibling"] (Some "sibling");
      List.iter (fun (up, expected) ->
        A.extend_selection up;
        expect "Upward range retains explicit children when its direction reverses" expected)
        [true, ["c2"; "sibling"]; true, ["c1"; "c2"; "sibling"];
         true, ["parent"; "c1"; "c2"; "sibling"];
         false, ["c1"; "c2"; "sibling"]];
      let linked = block ~children:[block "child" "Child"] "linked" "Linked" in
      let linking = {(block "linking" "") with Model.block_link = Some 9;
        block_embed_children = [linked]} in
      let linked_page = {(block ~children:[linked; block "t2" "Tail"] "target" "Target") with
        Model.block_is_page = true} in
      let page_link = {(block "page-link" "") with Model.block_link = Some 10;
        block_embed_children = [linked_page]} in
      model_stub := {Model.initial with route_page = Some
        (page [block "h1" "Head"; linking; page_link; block "h2" "Host tail"])};
      S.extra_sources := [];
      let register_embed embed =
        let scope = Outliner_projection.embedded_scope ~scope:"main" embed in
        S.extra_sources := [S.make_block_source ~scope ~kind:S.Outliner
          (fun () -> [S.rendered_block ~scope:"main" embed])] in
      List.iter (fun embed ->
        model_stub := {Model.initial with route_page = Some
          (page [block "before-embed" "Before"; embed; block "after-embed" "After"])};
        register_embed embed;
        S.st := Some (Signal.state (Signal.scheduler ()) {S.initial with
          selected = S.String_set.singleton "before-embed"; anchor = Some "before-embed"});
        A.move_selection_focus false;
        let target = (List.hd embed.Model.block_embed_children).Model.block_uuid in
        check "ArrowDown selects the rendered linked root rather than its invisible embed owner"
          (S.String_set.elements (S.selected ()) = [Option.get target]
           && S.editing_uuid () = None);
        check "Arrow-selected embedded roots retain the owner mapping used by Tab and Shift+Tab"
          (S.original_owner_in_scope ~scope:(S.selection_scope ()) (Option.get target)
           = (Option.get embed.Model.block_uuid, "main"));
        A.move_selection_focus true;
        check "ArrowUp returns from an embedded root to its preceding host row"
          (S.selected () = S.String_set.singleton "before-embed")) [linking;page_link];
      let embedded_source scope host =
        S.make_block_source ~scope ~kind:S.Outliner
          (fun () -> [S.rendered_block ~scope:"main" host]) in
      model_stub := {Model.initial with route_page = Some (page [linked; linking; page_link])};
      S.extra_sources := [embedded_source "first" linking; embedded_source "second" page_link];
      S.st := Some (Signal.state (Signal.scheduler ()) S.initial);
      let press ?(meta = false) ?(shift = false) scope uuid host =
        let target = Web_dom.create_element "div" in
        Web_dom.el_set_class target "ls-block";
        Web_dom.el_set_attr target "data-cid" scope;
        Web_dom.el_set_attr target "data-blockid" uuid;
        Option.iter (Web_dom.el_set_attr target "data-originalblockid") host;
        let ev = Ui_dom_web.ev_of (Stub_dom.make_event ~target "pointerdown") in
        Block_selection.pointerdown {ev with buttons = 1; meta; shift};
        Block_selection.pointerup ev;
        ignore (Block_selection.consume_suppress ()) in
      let toggle scope uuid host = press ~meta:true scope uuid host in
      let placements () = List.map (fun uuid ->
        fst (S.selected_owner_in_scope ~scope:(S.selection_scope ()) uuid)) (A.selected_uuids ()) in
      toggle "first" "linked" (Some "linking");
      toggle "second" "target" (Some "page-link");
      check "Modifier selection retains the host of each embed"
        (placements () = ["linking"; "page-link"]);
      let snapshot = Option.get (S.selection_snapshot ()) in
      A.clear_selection ();
      A.restore_selection_snapshot snapshot;
      toggle "second" "target" (Some "page-link");
      check "Deselecting a second embed leaves the first host selected"
        (placements () = ["linking"]);
      toggle "first" "linked" (Some "linking");
      toggle "main" "linked" None;
      toggle "second" "target" (Some "page-link");
      check "An ordinary selected source stays independent of a nested copy"
        (placements () = ["linked"; "page-link"]);
      model_stub := {Model.initial with route_page = Some (page [linking; linked; page_link])};
      A.clear_selection ();
      A.select_single_in ~scope:"main" "linked";
      check "A selected source after its embed keeps its own identity"
        (placements () = ["linked"]);
      S.set (fun st -> {st with selected=S.String_set.of_list ["linked"; "target"]});
      check "Range members resolve to their host even without a pointer press"
        (placements () = ["linked"; "page-link"]);
      let range_a = block "range-a" "A"
      and range_b = block "range-b" "B"
      and range_c = block "range-c" "C" in
      let range_embed = {(block "range-embed-b" "") with Model.block_link = Some 59;
        block_embed_children = [range_b]} in
      model_stub := {Model.initial with route_page = Some
        (page [range_embed; range_a; range_b; range_c])};
      S.extra_sources := [];
      S.st := Some (Signal.state (Signal.scheduler ()) S.initial);
      press ~meta:true "main" "range-a" None;
      press ~shift:true "main" "range-c" None;
      check "Range deletion keeps an embedded copy outside the range unselected"
        (A.selected_uuids () = ["range-a"; "range-b"; "range-c"]
         && placements () = ["range-a"; "range-b"; "range-c"]);
      let endpoint_source = block "endpoint-source" "Endpoint source" in
      let endpoint_between = block "endpoint-between" "Endpoint between" in
      let endpoint_host = {(block "endpoint-host" "") with Model.block_link = Some 60;
        block_embed_children = [endpoint_source]} in
      model_stub := {Model.initial with route_page = Some
        (page [endpoint_source; endpoint_between; endpoint_host; block "endpoint-tail" "Tail"])};
      register_embed endpoint_host;
      let reset_endpoint_selection () =
        S.st := Some (Signal.state (Signal.scheduler ()) {S.initial with
          selection_scope = "main";
          selected = S.String_set.singleton "endpoint-source";
          selected_hosts = S.Hosts.singleton "endpoint-source" ("endpoint-source", "main");
          anchor = Some "endpoint-source"}) in
      let endpoint_range_includes_between () =
        List.sort String.compare (A.selected_uuids ())
        = List.sort String.compare ["endpoint-source"; "endpoint-between"] in
      reset_endpoint_selection ();
      press ~shift:true (Outliner_projection.embedded_scope ~scope:"main" endpoint_host)
        "endpoint-source" (Some "endpoint-host");
      check "Shift-click range onto another occurrence includes the rows in between"
        (endpoint_range_includes_between ());
      reset_endpoint_selection ();
      press ~shift:true "main" "endpoint-source" (Some "endpoint-host");
      check "The clicked embed row supplies its exact range endpoint"
        (endpoint_range_includes_between ());
      check "Selecting both occurrences targets the embed for structural edits"
        (List.mem "endpoint-host" (placements ()));
      press ~shift:true "main" "endpoint-tail" None;
      check "A second Shift-click extends from the original source"
        (S.is_selected "endpoint-between" && S.is_selected "endpoint-tail");
      press ~shift:true "main" "endpoint-between" None;
      check "Shrinking back to the middle releases the embed host"
        (endpoint_range_includes_between () && placements () = ["endpoint-source"; "endpoint-between"]);
      A.clear_selection ();
      press ~meta:true "main" "endpoint-source" (Some "endpoint-host");
      press ~shift:true "main" "endpoint-tail" None;
      check "A row with an explicit embed host anchors the range on that host"
        (not (S.is_selected "endpoint-between") && placements () = ["endpoint-host"; "endpoint-tail"]);
      let endpoint_scope = Outliner_projection.embedded_scope ~scope:"main" endpoint_host in
      S.st := Some (Signal.state (Signal.scheduler ()) S.initial);
      press ~shift:true endpoint_scope "endpoint-source" (Some "endpoint-host");
      press ~shift:true "main" "endpoint-tail" None;
      check "A first Shift-click on an embed starts the next range at the embed"
        (not (S.is_selected "endpoint-between") && placements () = ["endpoint-host"; "endpoint-tail"]);
      A.clear_selection ();
      press ~meta:true "main" "endpoint-between" None;
      press ~meta:true endpoint_scope "endpoint-source" (Some "endpoint-host");
      check "Adding an embed keeps the toolbar in the surrounding outline"
        (S.selection_scope () = "main" && S.is_selected "endpoint-between"
         && S.is_selected "endpoint-source");
      let list_scope = "result-list" in
      let projected = S.rendered_block ~scope:list_scope endpoint_host in
      S.extra_sources := [S.make_block_source ~scope:list_scope ~kind:S.Outliner
        (fun () -> [projected; endpoint_between; endpoint_source; block "endpoint-tail" "Tail"])];
      A.clear_selection ();
      press ~meta:true list_scope "endpoint-source" None;
      press ~shift:true list_scope "endpoint-tail" None;
      check "A projected embed above the clicked source cannot capture the range"
        (not (S.is_selected "endpoint-between") && placements () = ["endpoint-source"; "endpoint-tail"]);
      let duplicate_source = block "duplicate-source" "Duplicate source" in
      let duplicate_host = {(block "duplicate-host" "") with Model.block_link = Some 60;
        block_embed_children = [duplicate_source]} in
      model_stub := {Model.initial with route_page = Some
        (page [block "duplicate-before" "Before"; duplicate_source; duplicate_host])};
      let duplicate_scope = Outliner_projection.embedded_scope ~scope:"main" duplicate_host in
      S.extra_sources := [S.make_block_source ~scope:duplicate_scope ~kind:S.Outliner
        (fun () -> [S.rendered_block ~scope:"main" duplicate_host])];
      S.st := Some (Signal.state (Signal.scheduler ()) S.initial);
      press ~meta:true duplicate_scope "duplicate-source" (Some "duplicate-host");
      press ~shift:true "main" "duplicate-before" None;
      let delete_hosts () =
        List.filter_map (fun (b : Model.block) ->
          Option.map (fun uuid -> fst (S.selected_owner_in_scope
            ~scope:(S.selection_scope ()) uuid)) b.Model.block_uuid)
          (A.selected_snapshot ~for_delete:true ()).roots in
      check "A range anchored on an embed keeps the anchor's host for deletion"
        (delete_hosts () = ["duplicate-before"; "duplicate-host"]);
      A.clear_selection ();
      S.set (fun st -> {st with
        selection_scope = "main";
        selected = S.String_set.singleton "duplicate-source";
        selected_hosts = S.Hosts.of_list ["duplicate-source", ("duplicate-host", "main")]});
      A.begin_block_drag ~scope:"main" "duplicate-source";
      check "Dragging an unselected source occurrence does not move its selected embed"
        (A.dragged_block_uuids "duplicate-source" = ["duplicate-source"]);
      A.end_block_drag ();
      let range_scope = Outliner_projection.embedded_scope ~scope:"main" range_embed in
      let repeated = [range_b; range_a; range_embed; range_c] in
      model_stub := {Model.initial with route_page = Some (page repeated)};
      register_embed range_embed;
      A.clear_selection ();
      toggle range_scope "range-b" (Some "range-embed-b");
      press ~shift:true "main" "range-a" None;
      check "Extending back from an embed excludes the preceding source"
        (placements () = ["range-a"; "range-embed-b"]);
      A.clear_selection ();
      toggle range_scope "range-b" (Some "range-embed-b");
      A.begin_block_drag ~scope:"main" "range-b";
      check "Dragging the source leaves the selected embed in place"
        (A.dragged_block_uuids "range-b" = ["range-b"]);
      A.end_block_drag ();
      toggle "main" "range-c" None;
      toggle range_scope "range-b" (Some "range-embed-b");
      let row_event name uuid y =
        let target = Web_dom.create_element "div" in
        Web_dom.el_set_class target "ls-block";
        Web_dom.el_set_attr target "data-cid" "main";
        Web_dom.el_set_attr target "data-blockid" uuid;
        let ev = Ui_dom_web.ev_of (Stub_dom.make_event ~target name) in
        {ev with buttons = 1; y} in
      let get_selection : Js.Json.t = Stub_dom.get_field (Stub_dom.window ()) "getSelection" in
      Stub_dom.set_field (Stub_dom.window ()) "getSelection"
        (fun () -> [%mel.obj {removeAllRanges = (fun () -> ())}]);
      Block_selection.pointerdown (row_event "pointerdown" "range-b" 0.);
      Block_selection.pointermove (row_event "pointermove" "range-a" 26.);
      Block_selection.pointermove (row_event "pointermove" "range-c" 78.);
      check "Dragging across the embed selects its structural host"
        (placements () = ["range-a"; "range-embed-b"; "range-c"]);
      Block_selection.pointermove (row_event "pointermove" "range-a" 26.);
      check "Reversing the drag uses the original source"
        (placements () = ["range-b"; "range-a"]);
      Block_selection.extend_to "range-c";
      Block_selection.pointermove (row_event "pointermove" "range-a" 26.);
      Block_selection.pointerup (row_event "pointerup" "range-a" 26.);
      Stub_dom.set_field (Stub_dom.window ()) "getSelection" get_selection;
      ignore (Block_selection.consume_suppress ());
      check "A fresh drag from source row padding replaces the old embed anchor"
        (placements () = ["range-b"; "range-a"]);
      A.select_single_in ~scope:"main" "range-a";
      A.move_selection_focus false;
      A.extend_selection false;
      check "Shift-Down extends from the arrow-selected occurrence"
        (placements () = ["range-embed-b"; "range-c"]);
      model_stub := {Model.initial with route_page = Some (page [range_embed; range_c])};
      A.clear_selection ~scope:"main" ();
      A.select_all ();
      check "Select All targets a leading embed and leaves the external source alone"
        (placements () = ["range-embed-b"; "range-c"]);
      let reference = S.rendered_block_tree ~scope:"list" (block ~children:repeated "root" "Root") in
      let embedded = List.nth reference.block_children 2 in
      S.extra_sources := [
        S.make_block_source ~scope:"list" ~kind:S.Outliner (fun () -> [reference]);
        S.make_block_source ~scope:"list:embed:range-embed-b" ~kind:S.Outliner (fun () -> [embedded])];
      A.select_single_in ~scope:"list" "range-a";
      A.move_selection_focus false;
      check "ArrowDown into a nested reference keeps the destination host"
        (placements () = ["range-embed-b"]);
      A.move_selection_focus false;
      check "ArrowDown leaves the nested reference at its following sibling"
        (placements () = ["range-c"]);
      let source = block "source" "Source" in
      let inner_host = {(block "inner-host" "") with Model.block_link = Some 61;
        block_embed_children = [source]} in
      let target_block = {(block "target-block" "Target") with Model.block_children = [inner_host]} in
      let outer_host = {(block "outer-host" "") with Model.block_link = Some 62;
        block_embed_children = [target_block]} in
      let reference_row = {(block "reference-row" "Reference") with
        Model.block_children = [outer_host; source]} in
      let outer_scope = "reference-row-scope" in
      let projected_row = S.rendered_block_tree ~scope:outer_scope reference_row in
      let projected_target = List.hd projected_row.Model.block_children in
      let nested_scope = outer_scope ^ ":embed:outer-host" in
      S.extra_sources := [S.make_block_source ~scope:outer_scope ~kind:S.Outliner
        ~focused_root:"reference-row" (fun () -> [projected_row]);
        S.make_block_source ~scope:nested_scope ~kind:S.Outliner
          ~focused_root:"target-block" (fun () -> [projected_target])];
      S.st := Some (Signal.state (Signal.scheduler ()) S.initial);
      toggle outer_scope "source" None;
      toggle nested_scope "target-block" (Some "outer-host");
      let delete_root_hosts () =
        List.sort String.compare (List.filter_map (fun (b : Model.block) ->
          Option.map (fun uuid -> fst (S.selected_owner_in_scope
            ~scope:(S.selection_scope ()) uuid)) b.Model.block_uuid)
          (A.selected_snapshot ~for_delete:true ()).roots) in
      check "A source after its nested embed remains a delete root"
        (delete_root_hosts () = ["outer-host"; "source"]);
      A.begin_block_drag ~scope:nested_scope "target-block";
      check "Dragging a selected embed carries the whole selection"
        (List.sort String.compare (A.dragged_block_uuids "target-block")
         = ["outer-host"; "source"]);
      A.end_block_drag ();
      model_stub := {Model.initial with route_page = Some (page [outer_host; source])};
      S.extra_sources := [];
      S.st := Some (Signal.state (Signal.scheduler ()) {S.initial with
        selection_scope = "main";
        selected = S.String_set.of_list ["source"; "target-block"];
        selected_hosts = S.Hosts.of_list ["source", ("source", "main");
          "target-block", ("outer-host", "main")]});
      check "Raw outline projections retain the same delete roots"
        (delete_root_hosts () = ["outer-host"; "source"]);
      let roots (snapshot : A.selected_snapshot) =
        List.filter_map (fun b -> b.Model.block_uuid) snapshot.A.roots in
      let delete_roots () = roots (A.selected_snapshot ~for_delete:true ()) in
      let embed_parent = block ~children:[linking] "parent" "Parent" in
      let middle = block "a" "A" and last = block "end" "End" in
      let another = {linking with Model.block_uuid = Some "another"} in
      let embed_scope = Outliner_projection.embedded_scope ~scope:"main" linking in
      let another_scope = Outliner_projection.embedded_scope ~scope:"main" another in
      S.extra_sources := [embedded_source embed_scope linking; embedded_source another_scope another];
      model_stub := {Model.initial with route_page = Some (page [middle; linking; another; last])};
      A.clear_selection ~scope:"main" ();
      toggle embed_scope "linked" (Some "linking");
      press ~shift:true "main" "end" None;
      check "A range through two embeds never cuts a source child as a separate root"
        (delete_root_hosts () = ["end"; "linking"]);
      List.iter (fun pair ->
        model_stub := {Model.initial with route_page = Some (page (middle :: pair @ [last]))};
        A.clear_selection ~scope:"main" ();
        A.select_all ();
        check "Select All prefers the embed over its source in either order"
          (delete_root_hosts () = ["a"; "end"; "linking"]);
        A.clear_selection ();
        toggle "main" "a" None;
        press ~shift:true "main" "end" None;
        check "A range containing both occurrences preserves the source and its children"
          (delete_root_hosts () = ["a"; "end"; "linking"]))
        [[linking; linked]; [linked; linking]];
      model_stub := {Model.initial with route_page = Some (page [embed_parent; middle; linked])};
      S.st := Some (Signal.state (Signal.scheduler ())
        (S.collapsed_ui_transform ~scope:"main" "parent" true S.initial));
      toggle "main" "parent" None;
      toggle "main" "linked" None;
      check "A separately selected source remains a root beside a collapsed parent"
        (delete_roots () = ["parent"; "linked"]);
      model_stub := {Model.initial with route_page = Some (page [linking; middle; linked; last])};
      register_embed linking;
      A.clear_selection ();
      toggle "main" "a" None;
      press ~shift:true "main" "end" None;
      check "Shift-click keeps the source between the endpoints instead of an earlier embed"
        (placements () = ["a"; "linked"; "child"; "end"]);
      A.clear_selection ();
      toggle embed_scope "linked" (Some "linking");
      press ~shift:true "main" "end" None;
      press ~shift:true "main" "a" None;
      check "Shrinking a range past the source retains the original embed anchor"
        (placements () = ["linking"; "child"; "a"]);
      A.clear_selection ();
      toggle "main" "a" None;
      toggle embed_scope "linked" (Some "linking");
      A.begin_block_drag ~scope:embed_scope "linked";
      check "Dragging a selected embed moves its host with the other selected row"
        (A.dragged_block_uuids "linked" = ["linking"; "a"]);
      A.end_block_drag ();
      model_stub := {Model.initial with route_page = Some (page [linked; middle; linking; last])};
      A.select_single_in ~scope:"main" "a";
      A.extend_selection false;
      check "Shift-Down keeps the later embed in visual order"
        (placements () = ["a"; "linking"]);
      A.extend_selection true;
      check "Shift-Up retracts the later embed" (placements () = ["a"]);
      A.clear_selection ();
      toggle embed_scope "linked" (Some "linking");
      check "The selected embed retains its editing scope" (S.selection_scope () = embed_scope);
      toggle embed_scope "child" None;
      check "A selected embed still covers its projected children for deletion"
        (delete_roots () = ["linked"]);
      let nested = {linked_page with Model.block_children = [linked]} in
      model_stub := {Model.initial with route_page = Some (page [nested])};
      S.st := Some (Signal.state (Signal.scheduler ()) {S.initial with
        selected = S.String_set.of_list ["target"; "child"]});
      check "Detaching a page preserves a separately selected grandchild in the delete request"
        (roots (A.selected_snapshot ~for_delete:true ()) = ["target"; "child"]
         && roots (A.selected_snapshot ()) = ["target"]);
      let outline = [S.rendered_block ~scope:"reference" linking; block "after" "After"] in
      S.extra_sources := [S.make_block_source ~scope:"reference" ~kind:S.Outliner (fun () -> outline);
        S.make_block_source ~scope:"nested" ~kind:S.Outliner ~focused_root:"linked"
          (fun () -> [List.hd outline])];
      S.st := Some (Signal.state (Signal.scheduler ()) {S.initial with
        selection_scope="nested"; selected=S.String_set.singleton "linked"; anchor=Some "linked"});
      A.extend_selection false;
      check "Keyboard selection crosses the nested embed boundary"
        (A.selected_uuids () = ["linked"; "after"]);
      let parent = block ~children:[linking] "row" "Row" in
      let row = S.rendered_block_tree ~scope:"reference" parent in
      let nested_scope = "reference:embed:linking" in
      S.extra_sources := [
        S.make_block_source ~scope:"reference" ~kind:S.Outliner (fun () -> [row]);
        S.make_block_source ~scope:nested_scope ~kind:S.Outliner (fun () -> row.block_children)];
      A.clear_selection ();
      let control = Web_dom.create_element "a" in
      Web_dom.el_set_class control "block-control";
      Web_dom.el_set_attr control "href" "#";
      Web_dom.el_focus control;
      toggle nested_scope "child" None;
      check "Selecting a child releases keyboard focus from its expand control"
        (Option.bind (Ui_services.dom_active_element ())
           (fun el -> el.Ui_services.closest ".block-control") = None);
      check "A selected child in a nested reference embed resolves for deletion"
        (delete_roots () = ["child"]);
      A.clear_selection ();
      let count = Web_dom.create_element "button" in
      Web_dom.el_set_class count "block-refs-count";
      Web_dom.el_focus count;
      toggle nested_scope "linked" (Some "linking");
      check "A selected reference receives Delete after opening the reference count"
        (Option.bind (Ui_services.dom_active_element ())
           (fun el -> el.Ui_services.closest ".block-refs-count") = None
         && delete_root_hosts () = ["linking"]);
      A.clear_selection ();
      toggle "reference" "row" None;
      press ~shift:true nested_scope "child" None;
      check "Shift-click reaches a nested reference child in its own scope"
        (A.selected_uuids () = ["row"; "linked"; "child"]);
      let empty_page_link = {page_link with Model.block_embed_children =
        [{linked_page with Model.block_children = []}]} in
      model_stub := {Model.initial with route_page = Some
        (page [block "before-embed" "Before"; empty_page_link; block "after-embed" "After"])};
      register_embed empty_page_link;
      S.st := Some (Signal.state (Signal.scheduler ()) {S.initial with
        selected = S.String_set.singleton "before-embed"; anchor = Some "before-embed"});
      List.iter (fun expected ->
        A.move_selection_focus false;
        check "ArrowDown traverses an empty page embed without losing selection"
          (S.selected () = S.String_set.singleton expected)) ["target";"after-embed"];
      A.move_selection_focus false;
      check "ArrowDown at the end of the projection retains its selected row"
        (S.selected () = S.String_set.singleton "after-embed");
      S.st := Some (Signal.state (Signal.scheduler ()) {S.initial with
        selected = S.String_set.singleton "missing"; anchor = Some "missing"});
      A.move_selection_focus false;
      check "Arrow navigation leaves an unavailable selection unchanged"
        (S.selected () = S.String_set.singleton "missing");
      model_stub := {Model.initial with route_page = Some
        (page [block "h1" "Head"; linking; page_link; block "h2" "Host tail"])};
      S.extra_sources := [];
      S.st := Some (Signal.state (Signal.scheduler ()) {S.initial with
        selected = S.String_set.singleton "h1"; anchor = Some "h1"});
      check "Selection visual order projects linked identities at host depth"
        (A.flat_uuids () = ["h1"; "linked"; "child"; "target"; "linked"; "child"; "t2"; "h2"]);
      check "Cross-embed range includes duplicate linked occurrences in visual order"
        (A.range_between "child" "h2" = ["child"; "target"; "linked"; "child"; "t2"; "h2"]);
      check "An unavailable visual range endpoint yields no selection"
        (A.range_between "missing" "h2" = []);
      List.iter (fun expected -> A.extend_selection false;
        check "Shift-Down crosses projected embed subtrees using linked identities"
          (A.selected_uuids () = expected))
        [["h1"; "linked"]; ["h1"; "linked"; "target"]; ["h1"; "linked"; "target"; "h2"]];
      A.extend_selection false;
      check "Shift-Down selects the visual add-block footer without inventing a UUID"
        ((S.read ()).S.selected_footer = (Option.get (!model_stub).Model.route_page).Model.page_uuid
         && List.length (A.selected_uuids ()) = 4);
      A.extend_selection true;
      check "Shift-Up reverses footer selection before changing UUID membership"
        ((S.read ()).S.selected_footer = None && List.length (A.selected_uuids ()) = 4);
      check "Selection membership highlights a UUID in every scope"
        (S.is_selected_in_view ~scope:"other-embed" "linked" ("main", S.selected ()));
      check "Empty selection does not highlight an embedded occurrence"
        (not (S.is_selected_in_view ~scope:"other-embed" "linked" ("main", S.String_set.empty)));
      let selected = S.String_set.singleton "shared" in
      let shows scope = S.is_selected_in_view ~scope "shared" ("pane-2", selected) in
      check "a selection stays in the pane where it was made"
        (shows "pane-2" && not (shows "pane-3") && not (shows "main"));
      let embedded scope owner = S.make_block_source ~scope ~kind:S.Outliner
        (fun () -> [{linked with Model.block_original = Some ("link", owner)}]) in
      S.extra_sources := [embedded "first-embed" "main"; embedded "second-embed" "main";
        embedded "nested-embed" "second-embed"];
      let collapsed = S.collapsed_ui_transform ~scope:"first-embed" "linked" true S.initial in
      check "Embedded occurrences share immediate containing-outliner collapse state"
        (List.for_all (fun scope -> S.collapsed_in ~scope collapsed "linked")
          ["main"; "first-embed"; "second-embed"; "nested-embed"]);
      check "Independent sidebar containers retain independent root presentation"
        (not (S.collapsed_in ~scope:"sidebar" collapsed "linked"));
      let revealed = S.expand_occurrence_transform ~scope:"first-embed" "linked" collapsed in
      let collapse_view (state : S.t) : S.collapse_view =
        { cv_collapsed = state.collapsed; cv_expanded = state.expanded;
          cv_collapsed_ui = state.collapsed_ui; cv_expanded_ui = state.expanded_ui } in
      check "An occurrence expansion overrides owner collapse and the view default"
        (not (S.effective_collapsed_in_view ~scope:"first-embed" "linked" true
                (collapse_view revealed))
         && S.effective_collapsed_in_view ~scope:"second-embed" "linked" false
              (collapse_view revealed));
      let globally_expanded = {revealed with S.expanded = S.String_set.singleton "linked"} in
      check "Global expansion overrides the render default and owner collapse"
        (not (S.effective_collapsed_in_view ~scope:"second-embed" "linked" true
                (collapse_view globally_expanded))
         && S.collapsed_in ~scope:"second-embed" globally_expanded "linked");
      let expanded = S.collapsed_ui_transform ~scope:"second-embed" "linked" false collapsed in
      check "Expanding another occurrence synchronizes without a worker refresh"
        (List.for_all (fun scope -> not (S.collapsed_in ~scope expanded "linked"))
          ["main"; "first-embed"; "second-embed"; "nested-embed"]);
      let duplicate = {linking with Model.block_uuid = Some "duplicate-link"} in
      model_stub := {Model.initial with route_page = Some
        (page [linking; block "between" "Between"; duplicate; page_link; block "tail" "Tail"])};
      S.extra_sources := [];
      S.st := Some (Signal.state (Signal.scheduler ()) {S.initial with
        selected = S.String_set.singleton "linked"; anchor = Some "linked"});
      List.iter (fun expected -> A.extend_selection false;
        check "Shift-Down skips duplicate selected occurrences and includes the next embed root"
          (A.selected_uuids () = expected))
        [["linked"; "between"]; ["linked"; "between"; "target"]])

let test_page_delta_cyclic_embed_source ~finish =
  let donor_shell =
    {(block "donor" "Donor") with Model.block_db_id = Some 42}
  in
  (* The link back to the displayed page is cut in every occurrence. *)
  let route_id = 44 in
  let before = {(block "before" "") with Model.block_link = Some route_id} in
  let cyclic_host =
    {(block "host" "") with Model.block_link = Some 42}
  in
  let embedded_parent =
    {(block ~children:[before; cyclic_host] "parent" "Parent")
      with Model.block_order = Some "parent-order"}
  in
  let embedded_donor =
    {donor_shell with Model.block_children = [embedded_parent]}
  in
  let host =
    {(block "host" "") with Model.block_link = Some 42;
      block_embed_children = [embedded_donor]}
  in
  let parent =
    {(block ~children:[before; host] "parent" "Parent")
      with Model.block_order = Some "parent-order"}
  in
  let donor = {donor_shell with Model.block_children = [parent]} in
  let anchor = block "anchor" "Anchor" in
  let canon_parent = Wire.Map
    [ Wire.kw "block/uuid", Wire.Uuid "parent"
    ; Wire.kw "block/title", Wire.String "Parent"
    ; Wire.kw "block/order", Wire.String "parent-order" ] in
  let pair uuid order = Wire.Array [Wire.Uuid uuid; Wire.String order] in
  let patch remove upsert = Wire.Map
    [ Wire.kw "base-rev", Wire.Int 0
    ; Wire.kw "remove", Wire.Array remove
    ; Wire.kw "upsert", Wire.Array upsert ] in
  let delta = Wire.Map
    [ Wire.kw "rev", Wire.Int 77
    ; Wire.kw "blocks", Wire.Map [Wire.Uuid "parent", canon_parent]
    ; Wire.kw "deleted", Wire.Map []
    ; Wire.kw "children", Wire.Map
        [ Wire.Uuid "donor", patch [pair "parent" "parent-order"] []
        ; Wire.Uuid "anchor", patch [] [pair "parent" "parent-order"] ]
    ; Wire.kw "affected-keys", Wire.List [] ] in
  let helpers =
    { Page_delta.resolve = (fun bs -> Ui_task.resolve bs)
    ; fill_embeds = (fun bs -> Ui_task.resolve bs)
    ; merge_collapsed = (fun _ _ -> ())
    ; refresh_page_fields = (fun p -> Ui_task.resolve p) } in
  let restored blocks =
    let find uuid = List.find_opt (fun b -> b.Model.block_uuid = Some uuid) in
    let find_child uuid b = find uuid b.Model.block_children in
    let moved = Option.bind (find "anchor" blocks) (find_child "parent") in
    match Option.bind moved (find_child "host") with
    | Some {Model.block_embed_children = [linked]; _} ->
        linked.block_uuid = Some "donor" && linked.block_children = []
    | _ -> false in
  let roots = [donor; anchor] in
  let outer = {(block "outer" "") with Model.block_link = Some 43;
    block_embed_children = roots} in
  let apply blocks =
    Page_delta.reset ();
    let current = {(page blocks) with Model.page_db_id = Some route_id} in
    Page_delta.apply_to_page ~strict:false helpers current delta in
  let ( let* ) = Ui_task.bind in
  ignore (
    let* direct = apply roots in
    check "Undo moves the structural parent out of a cyclic embed"
      (match direct with
       | Page_delta.Applied p -> restored p.Model.page_blocks
       | _ -> false);
    let direct_embed = {(block "other" "") with Model.block_link = Some 42;
      block_embed_children = [embedded_donor]} in
    let check_embedded label blocks =
      let* result = apply blocks in
      check label (match result with
        | Page_delta.Applied p ->
            List.exists (fun b -> b.Model.block_uuid = Some "outer"
              && restored b.block_embed_children) p.Model.page_blocks
        | _ -> false);
      Ui_task.resolve () in
    let* () = check_embedded "Undo restores the donor when the whole page is embedded"
        [outer] in
    let* () = check_embedded "A later donor embed cannot hide the restored donor"
        [outer; direct_embed] in
    let* () = check_embedded "An earlier donor embed cannot hide the restored donor"
        [direct_embed; outer] in
    let* missing = apply [direct_embed; anchor] in
    check "Moving out of the only cyclic copy requires a refetch"
      (missing = Page_delta.Failed);
    (* Each projection of the same parent cuts a different link. *)
    let projection link =
      let linked uuid target =
        let children = if target = link then [] else [block uuid "Linked"] in
        {(block ("link-" ^ uuid) "") with Model.block_link = Some target;
          block_embed_children = children} in
      let copy = {parent with Model.block_children = [linked "a" 50; linked "b" 51]} in
      let source = {donor_shell with Model.block_children = [copy]} in
      {(block (string_of_int link) "") with Model.block_link = Some link;
        block_embed_children = [source; anchor]} in
    let* both = apply [projection 50; projection 51] in
    let visible (root : Model.block) =
      match root.block_embed_children with
      | [_; {block_children = [moved]; _}] ->
          List.concat_map (fun b -> b.Model.block_embed_children) moved.block_children
          |> List.map (fun b -> b.Model.block_uuid)
      | _ -> [] in
    check "Each destination restores links outside its own cycle"
      (match both with
       | Page_delta.Applied p -> List.map visible p.Model.page_blocks = [[Some "b"]; [Some "a"]]
       | _ -> false);
    Page_delta.reset ();
    finish ();
    Ui_task.resolve ())

let test_embedded_undo ~finish =
  let module S = Editor_state in
  let module A = Editor_actions in
  let saved_model = !model_stub and saved_state = !S.st and saved_sources = !S.extra_sources in
  let target = block "undo-target" "Embedded only" in
  let host = {(block "undo-host" "") with Model.block_link = Some 92;
    block_embed_children = [target]} in
  (* Keep both presentations in the raw main outline. Without the restored
     placement the anchor lookup finds the ordinary source row first. *)
  model_stub := {Model.initial with route_page = Some (page [target; host])};
  S.extra_sources := [];
  S.st := Some (Signal.state (Signal.scheduler ()) {S.initial with
    selection_scope = "main";
    selected = S.String_set.singleton "undo-target";
    selected_hosts = S.Hosts.of_list ["undo-target", ("undo-host", "main")];
    anchor = Some "undo-target"});
  let cursor = S.history_cursor () in
  S.set (fun st -> {st with S.selected_hosts = S.Hosts.empty});
  ignore (A.restore_history (Wire.Map
    [ Wire.kw "editor-cursors", Wire.List [cursor]
    ; Wire.kw "undo?", Wire.Bool true ]));
  ignore (Ui_services.timers_timeout (fun () ->
    check "Undo restores the selected embed placement"
      (fst (S.selected_owner_in_scope ~scope:"main" "undo-target") = "undo-host");
    model_stub := saved_model; S.st := saved_state; S.extra_sources := saved_sources;
    finish ()) 20)

let test_embedded_enter ~finish =
  let module S = Editor_state in
  let module A = Editor_actions in
  let saved_model = !model_stub and saved_state = !S.st and saved_sources = !S.extra_sources in
  let saved_focus = !S.pending_focus in
  let child = block "enter-child" "Embedded child" in
  let target = block ~children:[child] "enter-target" "Embedded only" in
  let host = {(block "enter-host" "") with Model.block_link = Some 91;
    block_embed_children = [target]} in
  let journal = {(block "enter-journal" "Dec 24th, 2026") with
    Model.block_is_page = true; block_tag_idents = ["logseq.class/Journal"]} in
  let reference_row = {(block "enter-reference" "Reference") with
    Model.block_children = [host; journal]} in
  let outer_scope = "enter-reference-row" in
  let projected_row = S.rendered_block_tree ~scope:outer_scope reference_row in
  let projected_target = List.hd projected_row.Model.block_children in
  let nested_scope = outer_scope ^ ":embed:enter-host" in
  model_stub := {Model.initial with repo = Some "enter-test";
    route_page = Some (page [block "enter-unrelated" "Unrelated"])};
  S.extra_sources := [S.make_block_source ~scope:outer_scope ~kind:S.Outliner
    ~focused_root:"enter-reference" (fun () -> [projected_row]);
    S.make_block_source ~scope:nested_scope ~kind:S.Outliner
      ~focused_root:"enter-target" (fun () -> [projected_target])];
  S.st := Some (Signal.state (Signal.scheduler ()) {S.initial with
    selection_scope = outer_scope;
    selected = S.String_set.singleton "enter-target";
    selected_hosts = S.Hosts.of_list ["enter-target", ("enter-host", outer_scope)];
    anchor = Some "enter-target"});
  A.open_selected_block ~at_end:true ();
  ignore (Ui_services.timers_timeout (fun () ->
    check "Enter opens a ctrl-clicked embed in its occurrence scope"
      (match S.editing () with
       | Some editing -> editing.S.uuid = "enter-target" && editing.S.scope = nested_scope
       | None -> false);
    S.st := Some (Signal.state (Signal.scheduler ()) {S.initial with
      selection_scope = outer_scope;
      selected = S.String_set.of_list ["enter-reference"; "enter-child"];
      selected_hosts = S.Hosts.of_list ["enter-reference", ("enter-reference", outer_scope);
                                       "enter-child", ("enter-child", nested_scope)];
      anchor = Some "enter-child"});
    A.open_selected_block ~at_end:true ();
    ignore (Ui_services.timers_timeout (fun () ->
      check "Enter edits the last selected child in its own embed scope"
        (match S.editing () with
         | Some editing -> editing.S.uuid = "enter-child" && editing.S.scope = nested_scope
         | None -> false);
      S.st := Some (Signal.state (Signal.scheduler ()) {S.initial with
        selection_scope = outer_scope;
        selected = S.String_set.singleton "enter-journal";
        selected_hosts = S.Hosts.of_list ["enter-journal", ("enter-journal", outer_scope)];
        anchor = Some "enter-journal"});
      A.open_selected_block ~at_end:true ();
      ignore (Ui_services.timers_timeout (fun () ->
        check "Enter keeps a selected journal row read-only"
          (S.editing () = None
           && S.String_set.mem "enter-journal" (S.value ()).S.selected);
        model_stub := saved_model; S.st := saved_state; S.extra_sources := saved_sources;
        S.pending_focus := saved_focus;
        finish ()) 20)) 20)) 20)

let test_journal_table_popup_readonly () =
  let journal = {(block "table-journal" "Dec 24th, 2026") with
    Model.block_is_page = true; block_tag_idents = ["logseq.class/Journal"]} in
  Views_popup.close_all ();
  Fun.protect ~finally:Views_popup.close_all (fun () ->
    Table_title_editor.show ~anchor:"table-title-test-journal" ~column_width:240 journal;
    check "Journal table rows do not open an empty editor popup"
      (!(Views_popup.open_popups) = []))

let () = test_journal_table_popup_readonly ()

let test_retired_embed_selection () =
  let module S = Editor_state in
  let module A = Editor_actions in
  let saved_model = !model_stub and saved_state = !S.st and saved_sources = !S.extra_sources in
  let saved_focus = !S.pending_focus in
  Fun.protect ~finally:(fun () ->
    model_stub := saved_model; S.st := saved_state; S.extra_sources := saved_sources;
    S.pending_focus := saved_focus) (fun () ->
    model_stub := {Model.initial with route_page = Some (page [block "other" "Other"])};
    S.extra_sources := [];
    List.iter (fun selected ->
      S.st := Some (Signal.state (Signal.scheduler ()) {S.initial with
        selection_scope = "retired-embed"; selected = S.String_set.of_list selected});
      S.pending_focus := None;
      let snapshot = try Some (A.selected_snapshot ()) with Not_found -> None in
      check "Retired embed selection remains unresolved instead of throwing"
        (Option.fold ~none:false ~some:(fun snapshot ->
          S.String_set.equal snapshot.A.unresolved (S.String_set.of_list selected)) snapshot);
      List.iter (fun indent ->
        let completed = try A.indent_or_outdent ~indent; true with Not_found -> false in
        check "Tab and Shift-Tab do not act on a retired embedded identity"
          (completed && !S.pending_focus = None && S.String_set.elements (S.selected ()) = selected))
        [true;false]) [[];["linked-page"]])

(* ---- Update.update: remaining arm ---- *)

let test_update_noop () =
  let m0 = Model.initial in
  check "noop identity" (Update.update m0 Action.Noop == m0)

(* ---- Decode: collection wrappers ---- *)

let test_decode7 () =
  let nb u t =
    wmap
      [ ("block/uuid", Wire.Uuid u); ("block/title", Wire.String t)
      ; ("logseq.property/order-list-type", Wire.String "number") ]
  in
  let ol u t ty =
    wmap
      [ ("block/uuid", Wire.Uuid u); ("block/title", Wire.String t)
      ; ("logseq.property/order-list-type", Wire.String ty) ]
  in
  let bs =
    Decode.blocks_of_wire (Wire.Array [ nb "a" "A"; nb "b" "B" ])
  in
  eqi "blocks_of_wire count" 2 (List.length bs);
  check "blocks_of_wire order idx"
    ((List.nth bs 0).Model.block_order_index = Some 1
    && (List.nth bs 1).Model.block_order_index = Some 2);
  (* order_index resets when the list type changes; unlisted = None *)
  let bs2 =
    Decode.blocks_of_wire
      (Wire.Array
         [ nb "a" "a"; ol "b" "b" "bullet"; nb "c" "c"
         ; wmap [ ("block/uuid", Wire.Uuid "d") ] ])
  in
  check "order resets on type change"
    (List.map (fun (b : Model.block) -> b.block_order_index) bs2
    = [ Some 1; Some 1; Some 1; None ]);
  check "blocks_of_wire non-seq" (Decode.blocks_of_wire Wire.Nil = []);
  (* mark_default_collapsed: page blocks collapse, others don't *)
  let pb = Decode.block_of_wire (wmap [ ("block/uuid", Wire.Uuid "p"); ("block/name", Wire.String "p") ]) in
  let rb = Decode.block_of_wire (wmap [ ("block/uuid", Wire.Uuid "r") ]) in
  check "mark_default_collapsed"
    ((Decode.mark_default_collapsed pb).Model.block_default_collapsed
    && not (Decode.mark_default_collapsed rb).Model.block_default_collapsed);
  (* pages_only keeps only page subtrees *)
  let tree =
    { (block ~children:[ block "k" "c"; { (block "kp" "cp") with
        Model.block_is_page = true } ] "r" "r")
      with Model.block_is_page = true }
  in
  let kept = Decode.pages_only [ tree; block "x" "y" ] in
  check "pages_only drops non-pages"
    (List.length kept = 1
    && List.length (List.hd kept).Model.block_children = 1
    && (List.hd (List.hd kept).Model.block_children).block_uuid = Some "kp")

(* ---- Edn: more edge cases ---- *)

(* ---- Sdk_convert: wire <-> json ---- *)

let json_obj kvs =
  let d = Js.Dict.empty () in
  List.iter (fun (k, v) -> Js.Dict.set d k v) kvs;
  Js.Json.object_ d

let test_sdk_convert2 () =
  (* entity maps with uuid+title gain content/fullTitle aliases *)
  let j =
    Sdk_json.to_js (Sdk_convert.json_of_wire
      (wmap
         [ ("block/uuid", Wire.Uuid "u"); ("block/title", Wire.String "t") ]))
  in
  eqs "content alias" "{\"uuid\":\"u\",\"title\":\"t\",\"content\":\"t\",\"fullTitle\":\"t\"}"
    (Js.Json.stringify j);
  (* result side: hidden keys out, tag refs reduced *)
  let rj =
    Sdk_json.to_js (Sdk_convert.result_json_of_wire
      (wmap
         [ ("block/tx-id", Wire.Int 9)
         ; ("block/tags", Wire.Set [ wmap [ ("db/id", Wire.Int 4) ] ]) ]))
  in
  eqs "result hides + reduces" "{\"tags\":[4]}"
    (Js.Json.stringify rj);
  (* wire_of_json direction *)
  let jn = Js.Json.number 3.5 in
  check "wire_of_json float"
    (Sdk_convert.wire_of_json (Sdk_json.of_js jn) = Wire.Float 3.5);
  check "wire_of_json int"
    (Sdk_convert.wire_of_json (Sdk_json.of_js (Js.Json.number 4.)) = Wire.Int 4);
  check "wire_of_json bool"
    (Sdk_convert.wire_of_json (Sdk_json.of_js (Js.Json.boolean true)) = Wire.Bool true);
  check "wire_of_json null"
    (Sdk_convert.wire_of_json (Sdk_json.of_js Js.Json.null) = Wire.Nil);
  check "wire_of_json string"
    (Sdk_convert.wire_of_json (Sdk_json.of_js (Js.Json.string "x")) = Wire.String "x");
  let jo = Sdk_json.of_js (json_obj [ ("k", Js.Json.string "v"); ("n", Js.Json.number 2.) ]) in
  check "wire_of_json object"
    (Sdk_convert.wire_of_json jo
     = Wire.Map
         [ (Wire.String "k", Wire.String "v"); (Wire.String "n", Wire.Int 2) ])

(* ---- Sdk_util pure helpers ---- *)

let test_sdk_util2 () =
  let u = "aaaaaaaa-1111-2222-3333-444444444444" in
  eq "page_ref_names" [ "Page X"; "Y" ]
    (Sdk_util.page_ref_names ("see [[Page X]] and [[" ^ u ^ "]] or [[Y]]"))
    (String.concat ",");
  check "page_ref_names dedup"
    (Sdk_util.page_ref_names "[[A]] [[A]]" = [ "A" ]);
  eqs "replace_all" "x-b-x" (Sdk_util.replace_all "a-b-a" ~pat:"a" ~rep:"x");
  eqs "replace_all empty pat" "ab"
    (Sdk_util.replace_all "ab" ~pat:"" ~rep:"x");
  check "collect_title_strings"
    (Sdk_util.collect_title_strings
       (wmap
          [ ("block/title", Wire.String "t1")
          ; ( "nested"
            , Wire.Array [ wmap [ ("block/title", Wire.String "t2") ] ] )
          ])
       []
    = [ "t2"; "t1" ]);
  eqs "edn_escape" "a\\\\b\\\"c" (Sdk_util.edn_escape "a\\b\"c");
  eq "hashtag_names" [ "tag1"; "tag_2" ]
    (Sdk_util.hashtag_names "#tag1 and mid#no and #tag_2 x#no")
    (String.concat ",");
  (* '{' of '#{' is not a boundary char — set literals don't tag *)
  check "hashtag dedup" (Sdk_util.hashtag_names "#a #a" = [ "a" ])

let test_sdk_util3 () =
  let known = [ ("page x", "u-px"); ("tag1", "u-t1") ] in
  let w =
    Sdk_util.rewrite_title_refs ~tags:[ "tag1" ] known
      (wmap [ ("block/title", Wire.String "see [[Page X]] and #tag1") ])
  in
  eqs "title rewritten" "see [[u-px]] and #tag1"
    (Option.get (Wire.map_get_string w "block/title"));
  let refs =
    match Wire.get w "block/refs" with
    | Some (Wire.List xs) -> xs
    | _ -> []
  in
  eqi "refs stubs" 2 (List.length refs);
  check "ref stub shape"
    (Wire.get (List.hd refs) "block/name" = Some (Wire.String "page x")
    && Wire.get (List.hd refs) "block/uuid" = Some (Wire.Uuid "u-px")
    && Wire.get (List.hd refs) "block/type" = Some (Wire.String "page"));
  let tags =
    match Wire.get w "block/tags" with
    | Some (Wire.List xs) -> xs
    | _ -> []
  in
  eqi "tags stubs" 1 (List.length tags);
  check "tag stub has no type"
    (Wire.get (List.hd tags) "block/name" = Some (Wire.String "tag1")
    && Wire.get (List.hd tags) "block/type" = None);
  (* non-class hashtag still refs but doesn't tag *)
  let w2 =
    Sdk_util.rewrite_title_refs ~tags:[] known
      (wmap [ ("block/title", Wire.String "hi #tag1") ])
  in
  check "unclassed hashtag refs only"
    (match Wire.get w2 "block/refs", Wire.get w2 "block/tags" with
     | Some (Wire.List [ _ ]), None -> true
     | _ -> false);
  check "no refs -> untouched"
    (Sdk_util.rewrite_title_refs ~tags:[] known
       (wmap [ ("block/title", Wire.String "plain") ])
     = wmap [ ("block/title", Wire.String "plain") ]);
  check "block_of_pair map"
    (Wire.block_of_pair
       (wmap [ ("block", Wire.Int 3) ]) = Some (Wire.Int 3));
  check "block_of_pair seq"
    (Wire.block_of_pair
       (Wire.Array [ Wire.Int 1; Wire.Int 9 ]) = Some (Wire.Int 9));
  check "block_of_pair junk"
    (Wire.block_of_pair (Wire.Int 5) = None)

let test_sdk_util4 () =
  check "eid number"
    (Sdk_util.eid_wire_of_json (Js.Json.number 5.)
     = Some (Wire.Int64 5L));
  check "eid string"
    (Sdk_util.eid_wire_of_json (Js.Json.string "u")
     = Some (Wire.String "u"));
  check "eid id map"
    (Sdk_util.eid_wire_of_json (json_obj [ ("id", Js.Json.number 7.) ])
     = Some (Wire.Int64 7L));
  check "eid uuid map"
    (Sdk_util.eid_wire_of_json
       (json_obj [ ("uuid", Js.Json.string "u") ])
     = Some (Wire.String "u"));
  check "eid junk" (Sdk_util.eid_wire_of_json Js.Json.null = None);
  let cls =
    wmap
      [ ( "block/tags"
        , Wire.Array [ wmap [ ("db/ident", Wire.kw "logseq.class/Tag") ] ]
        )
      ]
  in
  check "is_class_entity yes" (Sdk_util.is_class_entity cls);
  check "is_class_entity no"
    (not
       (Sdk_util.is_class_entity
          (wmap
             [ ( "block/tags"
               , Wire.Array [ wmap [ ("db/ident", Wire.kw "user/x") ] ] )
             ])));
  check "is_class_entity missing"
    (not (Sdk_util.is_class_entity (wmap [])));
  eq "block_uuid_of" (Some "u")
    (Sdk_util.block_uuid_of (wmap [ ("block/uuid", Wire.Uuid "u") ]))
    (function
      | Some s -> s
      | None -> "none")

(* ---- Sdk_write pure op-building ---- *)

let test_sdk_write () =
  check "url_like http" (Sdk_write.url_like "https://x.y");
  check "url_like custom scheme" (Sdk_write.url_like "zotero://x");
  check "url_like plain" (not (Sdk_write.url_like "just text"));
  check "url_like leading digit scheme"
    (not (Sdk_write.url_like "9lives:x"));
  eqs "infer checkbox" "checkbox"
    (Sdk_write.infer_property_type (Wire.Bool true));
  eqs "infer number" "number" (Sdk_write.infer_property_type (Wire.Int 3));
  eqs "infer url" "url"
    (Sdk_write.infer_property_type (Wire.String "https://x"));
  eqs "infer url set" "url"
    (Sdk_write.infer_property_type
       (Wire.Set [ Wire.String "a://x"; Wire.String "b://y" ]));
  eqs "infer json" "json" (Sdk_write.infer_property_type (Wire.Map []));
  eqs "infer default" "default"
    (Sdk_write.infer_property_type (Wire.String "plain"));
  eqs "property_name_of_ident" "tail"
    (Sdk_write.property_name_of_ident "ns/tail");
  eqs "property_name_of_ident bare" "x"
    (Sdk_write.property_name_of_ident "x");
  let v = Sdk_write.stringify_wire (wmap [ ("a", Wire.Int 1) ]) in
  eqs "stringify_wire" "{\"a\":1}"
    (match v with Wire.String s -> s | _ -> "");
  eqs "str_wire string" "x"
    (match Sdk_write.str_wire (Wire.String "x") with
     | Wire.String s -> s
     | _ -> "");
  eqs "str_wire int" "4"
    (match Sdk_write.str_wire (Wire.Int 4) with
     | Wire.String s -> s
     | _ -> "")

let test_sdk_write2 () =
  let ent =
    Sdk_write.entry_ops ~reset:false "bu"
      ("k", "plugin.property._test_plugin/k", Wire.Int 1)
      (Wire.Map []) None
  in
  eqi "entry_ops upsert+set" 2 (List.length ent);
  check "entry_ops upsert shape"
    (match List.hd ent with
     | Wire.Array
         [ Wire.Keyword "upsert-property"
         ; Wire.Array [ Wire.Keyword "plugin.property._test_plugin/k"; spec; opts ]
         ] ->
         Wire.get spec "logseq.property/type" = Some (Wire.Keyword "number")
         && Wire.get spec "db/cardinality"
            = Some (Wire.Keyword "db.cardinality/one")
         && Wire.get opts "property-name" = Some (Wire.String "k")
     | _ -> false);
  check "entry_ops set shape"
    (match List.nth ent 1 with
     | Wire.Array
         [ Wire.Keyword "set-block-property"
         ; Wire.Array [ Wire.Uuid "bu"; Wire.Keyword _; Wire.Int 1 ] ] ->
         true
     | _ -> false);
  (* seq value -> cardinality many + one set per element *)
  let ent2 =
    Sdk_write.entry_ops ~reset:false "bu" ("k", "i", Wire.Array [ Wire.Int 1; Wire.Int 2 ])
      (Wire.Map []) None
  in
  eqi "entry_ops many sets" 3 (List.length ent2);
  (* existing prop -> no upsert *)
  let prop = wmap [ ("logseq.property/type", Wire.kw "number") ] in
  check "entry_ops existing prop"
    (match
       Sdk_write.entry_ops ~reset:false "bu" ("k", "i", Wire.Int 1)
         (Wire.Map []) (Some prop)
     with
     | [ Wire.Array (Wire.Keyword "set-block-property" :: _) ] -> true
     | _ -> false)

let test_sdk_write3 () =
  let prop = wmap [ ("logseq.property/type", Wire.kw "number") ] in
  (* nil value on existing prop -> remove op, then a set of nil *)
  check "entry_ops nil removes"
    (match
       Sdk_write.entry_ops ~reset:false "bu" ("k", "i", Wire.Nil)
         (Wire.Map []) (Some prop)
     with
     | [ Wire.Array
           [ Wire.Keyword "remove-block-property"
           ; Wire.Array [ Wire.Uuid "bu"; Wire.Keyword "i" ] ]
       ; _ ] -> true
     | _ -> false);
  (* many + reset on existing prop removes first *)
  let ops =
    Sdk_write.entry_ops ~reset:true "bu"
      ("k", "i", Wire.Array [ Wire.Int 1 ])
      (Wire.Map []) (Some prop)
  in
  check "entry_ops reset removes first"
    (match ops with
     | Wire.Array (Wire.Keyword "remove-block-property" :: _)
       :: Wire.Array (Wire.Keyword "set-block-property" :: _) :: _ ->
         true
     | _ -> false);
  (* json + many raises *)
  check "json+many raises"
    (try
       ignore
         (Sdk_write.entry_ops ~reset:false "bu"
            ("k", "i", Wire.Array [ Wire.Int 1 ])
            (wmap [ ("type", Wire.String "json") ]) None);
       false
     with
     | Js.Exn.Error _ -> true);
  (* existing prop + schema hint raises *)
  check "schema-hint on existing raises"
    (try
       ignore
         (Sdk_write.entry_ops ~reset:false "bu" ("k", "i", Wire.Int 1)
            (wmap [ ("type", Wire.String "number") ]) (Some prop));
       false
     with
     | Js.Exn.Error _ -> true);
  (* json conversion: map value stringified under json schema *)
  let ops2 =
    Sdk_write.entry_ops ~reset:false "bu" ("k", "i", Wire.Map [])
      (wmap [ ("type", Wire.String "json") ]) None
  in
  check "json value converted"
    (match List.nth ops2 1 with
     | Wire.Array
         [ _; Wire.Array [ _; _; Wire.String s ] ] -> s = "{}"
     | _ -> false)

let test_sdk_write4 () =
  let flat =
    Sdk_write.flat_map_of "u1" 2 (Some "pu")
      { Title_refs.title = "t"; refs = []; tags = [] }
  in
  check "flat_map_of"
    (Wire.get flat "block/title" = Some (Wire.String "t")
    && Wire.get flat "block/uuid" = Some (Wire.Uuid "u1")
    && Wire.get flat "block/level" = Some (Wire.Int 2)
    && Wire.get flat "block/parent"
       = Some (Wire.Array [ Wire.kw "block/uuid"; Wire.Uuid "pu" ]));
  check "flat_map_of no parent"
    (Wire.get
       (Sdk_write.flat_map_of "u1" 1 None
          { Title_refs.title = "t"; refs = []; tags = [] })
       "block/parent"
     = None);
  (* flatten_batch: preorder fold, children before their siblings' rest,
     reversed acc — callers List.rev *)
  let parent_uuid = "12345678-1234-4234-8234-123456789000" in
  let child_uuid = "12345678-1234-4234-8234-123456789001" in
  let tree =
    Wire.Array
      [ wmap
          [ ("content", Wire.String "p")
          ; ("uuid", Wire.Uuid parent_uuid)
          ; ( "children"
            , Wire.Array
                [ wmap
                    [ ("content", Wire.String "c")
                    ; ("uuid", Wire.String child_uuid) ] ] ) ]
      ]
  in
  let flats =
    List.rev (List.fold_left (Sdk_write.flatten_batch 1 None) []
                (Sdk_write.list_items tree))
  in
  check "flatten_batch shape"
    (match flats with
     | [ (pu, "p", 1, None, _); (cu, "c", 2, Some pu', _) ] ->
         pu = parent_uuid && cu = child_uuid && pu' = parent_uuid
     | _ -> false)

(* ---- Views_wire decoders ---- *)

let test_views_wire2 () =
  (* snapshot slots are keyed by [:resource <key>] vectors *)
  let snap =
    wmap
      [ ( "slots"
        , Wire.Map
            [ ( Wire.Array [ Wire.kw "resource"; Wire.String "rk" ]
              , wmap [ ("value", Wire.Int 9) ] ) ] ) ]
  in
  check "snapshot_slot_value"
    (Views_wire.snapshot_slot_value snap (Wire.String "rk")
     = Some (Wire.Int 9));
  check "snapshot_slot_value miss"
    (Views_wire.snapshot_slot_value snap (Wire.String "other") = None);
  let ent =
    Views_wire.decode_view_ent
      (wmap
         [ ("block/uuid", Wire.Uuid "vu"); ("db/id", Wire.Int 7)
         ; ("block/title", Wire.String "My View")
         ; ("logseq.property.view/type", Wire.kw "logseq.property.view/type.list")
         ; ("logseq.property.table/hidden-columns",
            Wire.Array [ Wire.kw "block/journal-day" ]) ])
  in
  check "decode_view_ent"
    (match ent with
     | Some v ->
         v.Views_wire.vu = "vu" && v.vid = 7 && v.vtitle = "My View"
         && v.vtype = "logseq.property.view/type.list"
         && v.vhidden = [ "block/journal-day" ]
     | None -> false);
  check "decode_view_ent no uuid -> None"
    (Views_wire.decode_view_ent (wmap []) = None);
  (* defaults when optional fields absent *)
  check "decode_view_ent defaults"
    (match
       Views_wire.decode_view_ent
         (wmap [ ("block/uuid", Wire.Uuid "v") ])
     with
     | Some v ->
         v.vtype = "logseq.property.view/type.table"
         && v.vhidden = [] && v.vordered = [] && v.vgroup_by = None
     | None -> false)

let test_views_wire3 () =
  let flat =
    Views_wire.decode_view_data
      (wmap
         [ ("count", Wire.Int 2)
         ; ("rows", Wire.Array [ Wire.Uuid "a"; Wire.Uuid "b" ])
         ; ("properties", Wire.Array [ Wire.kw "block/title" ])
         ; ( "row-previews"
           , Wire.Map [ (Wire.Uuid "a", wmap [ ("block/title", Wire.String "T") ]) ]
           )
         ])
  in
  check "view_data flat"
    (match flat with
     | Views_wire.VFlat { rows; count; previews; qprops } ->
         rows = [ "a"; "b" ] && count = 2 && qprops = [ "block/title" ]
         && Hashtbl.find previews "a"
            = wmap [ ("block/title", Wire.String "T") ]
     | _ -> false);
  let grouped =
    Views_wire.decode_view_data
      (wmap
         [ ("partition", Wire.kw "grouped")
         ; ( "groups"
           , Wire.Array
               [ wmap
                   [ ("value", Wire.String "g1")
                   ; ("rows", Wire.Array [ Wire.Uuid "x" ]) ] ] ) ])
  in
  check "view_data grouped"
    (match grouped with
     | Views_wire.VGrouped [ { gv = Wire.String "g1"; grows = [ "x" ] } ] ->
         true
     | _ -> false);
  let glist =
    Views_wire.decode_view_data
      (wmap
         [ ("partition", Wire.kw "grouped-list")
         ; ( "groups"
           , Wire.Array
               [ wmap
                   [ ("value", Wire.Nil)
                   ; ( "partitions"
                     , Wire.Array
                         [ wmap
                             [ ("breadcrumb-uuid", Wire.Uuid "bc")
                             ; ("rows", Wire.Array [ Wire.Uuid "r1" ]) ] ]
                     ) ] ] ) ])
  in
  check "view_data grouped-list"
    (match glist with
     | Views_wire.VGroupedList
         [ { glparts = [ ("bc", [ "r1" ]) ]; _ } ] -> true
     | _ -> false);
  check "view_data non-map empty"
    (Views_wire.decode_view_data (Wire.Int 1) = Views_wire.VEmpty)

let test_views_wire4 () =
  eqs "prop_text str" "s" (Views_wire.prop_text (Wire.String "s"));
  eqs "prop_text int" "4" (Views_wire.prop_text (Wire.Int 4));
  eqs "prop_text float" "2.5" (Views_wire.prop_text (Wire.Float 2.5));
  eqs "prop_text bool" "true" (Views_wire.prop_text (Wire.Bool true));
  eqs "prop_text kw" "a/b" (Views_wire.prop_text (Wire.kw "a/b"));
  eqs "prop_text map title" "t"
    (Views_wire.prop_text (wmap [ ("block/title", Wire.String "t") ]));
  eqs "prop_text list join" "a, b"
    (Views_wire.prop_text
       (Wire.List [ Wire.String "a"; Wire.String "b" ]));
  eqs "prop_text nil" "" (Views_wire.prop_text Wire.Nil)

(* ---- Views_state sorting/filters wire roundtrips ---- *)

(* ---- Views_table pure helpers ---- *)

let test_views_table2 () =
  (* fmt_cell_value: Int under datetime col formats, others prop_text *)
  let col_dt = { (Views_table.created_column ()) with Views_state.c_type = "datetime" } in
  let s = Views_table.fmt_cell_value col_dt (Wire.Int 0) in
  check "fmt_cell_value datetime shape"
    (String.length s = 16 && String.get s 4 = '-' && String.get s 10 = ' ');
  eqs "fmt_cell_value plain" "5"
    (Views_table.fmt_cell_value (Views_table.title_column ()) (Wire.Int 5));
  (* cell_value: builtin reads directly, else property map fallback *)
  let blk =
    wmap
      [ ("block/title", Wire.String "T")
      ; ( "block/properties"
        , wmap [ ("user.prop/x", Wire.Int 9) ] ) ]
  in
  check "cell_value builtin"
    (Views_table.cell_value blk (Views_table.title_column ())
     = Wire.String "T");
  let user_col =
    { Views_state.c_id = "user.prop/x"; c_name = "X"; c_type = "default"
    ; c_prop = None; c_disable_hide = false; c_many = false }
  in
  check "cell_value props fallback"
    (Views_table.cell_value blk user_col = Wire.Int 9);
  check "cell_value missing -> Nil"
    (Views_table.cell_value (wmap []) user_col = Wire.Nil);
  (* title text: select/id none, empty none *)
  let title_text blk col =
    match Views_wire.prop_text (Views_table.cell_value blk col) with
    | "" -> None
    | t -> Some t
  in
  check "title_text select none"
    (title_text blk (Views_table.select_column ()) = None);
  check "title_text value" (title_text blk (Views_table.title_column ()) = Some "T");
  check "title_text empty none"
    (title_text (wmap []) (Views_table.title_column ()) = None)

(* ---- Properties_data pure helpers ---- *)

let test_props_data () =
  let row =
    wmap
      [ ("property-id", Wire.kw "user.prop/x")
      ; ( "property"
        , wmap
            [ ("block/title", Wire.String "X")
            ; ("logseq.property/type", Wire.kw "number")
            ; ("db/cardinality", Wire.kw "db.cardinality/many")
            ; ("logseq.property/hide?", Wire.Bool true)
            ; ("logseq.property/hide-empty-value", Wire.Bool true)
            ; ( "logseq.property/ui-position"
              , wmap [ ("db/ident", Wire.kw "logseq.property.ui-position/block-right") ] )
            ; ("property/closed-values", Wire.Array [ Wire.Int 1 ]) ] )
      ; ("value", Wire.Int 5) ]
  in
  eq "row_ident" (Some "user.prop/x")
    (Properties_data.row_ident row)
    (function
      | Some s -> s
      | None -> "none");
  eqs "row_title" "X" (Properties_data.row_title row);
  eqs "row_type" "number" (Properties_data.row_type row);
  check "row_many" (Properties_data.row_many row);
  eqi "row_closed_values" 1
    (List.length (Properties_data.row_closed_values row));
  check "row_hidden" (Properties_data.row_hidden row);
  check "row_hide_empty" (Properties_data.row_hide_empty row);
  eqs "row_position" "block-right"
    (Properties_data.row_position row);
  check "row_is_class_schema no"
    (not (Properties_data.row_is_class_schema row));
  check "row_is_class_schema"
    (Properties_data.row_is_class_schema
       (wmap [ ("schema?", Wire.Bool true) ]));
  (* defaults on sparse row *)
  let bare = wmap [ ("property-id", Wire.kw "p") ] in
  eqs "row defaults" "default" (Properties_data.row_type bare);
  eqs "row_position default" "properties"
    (Properties_data.row_position bare);
  check "row_ident missing" (Properties_data.row_ident (wmap []) = None)

let test_props_data2 () =
  (* default value substituted when value empty *)
  let row =
    wmap
      [ ( "property"
        , wmap [ ("logseq.property/default-value", Wire.Int 42) ] )
      ; ("value", Wire.Nil) ]
  in
  check "row_effective_value default"
    (Properties_data.row_effective_value row = Wire.Int 42);
  let eff = Properties_data.row_with_effective_value row in
  check "row_with_effective_value swaps"
    (Wire.get eff "value" = Some (Wire.Int 42));
  check "row_with_effective_value keeps own"
    (Properties_data.row_with_effective_value
       (wmap [ ("value", Wire.Int 1) ])
     = wmap [ ("value", Wire.Int 1) ]);
  (* tag_idents / ident entry helpers *)
  let ent =
    wmap
      [ ( "block/tags"
        , Wire.Set
            [ wmap [ ("db/ident", Wire.kw "a/b") ]
            ; Wire.Tagged ("e", wmap [ ("db/ident", Wire.kw "c/d") ]) ] )
      ]
  in
  eq "tag_idents" [ "a/b"; "c/d" ]
    (Properties_data.tag_idents ent) (String.concat ",");
  check "ident_entry_id"
    (Properties_data.ident_entry_id (wmap [ ("db/id", Wire.Int 3) ])
     = Some 3);
  check "ident_entry_ident kw"
    (Properties_data.ident_entry_ident
       (wmap [ ("db/ident", Wire.kw "a/b") ])
     = Some "a/b")

let test_props_data3 () =
  check "value_is_ref map"
    (Properties_data.value_is_ref (Wire.Map []));
  check "value_is_ref scalar no"
    (not (Properties_data.value_is_ref (Wire.Int 1)));
  eq "value_elems set" [ Wire.Int 1 ]
    (Properties_data.value_elems (Wire.Set [ Wire.Int 1 ]))
    (fun _ -> "x");
  eq "value_elems scalar wrap" [ Wire.String "a" ]
    (Properties_data.value_elems (Wire.String "a"))
    (fun _ -> "x");
  check "value_elems nil" (Properties_data.value_elems Wire.Nil = []);
  eqs "ref_title title" "T"
    (Properties_data.ref_title (wmap [ ("block/title", Wire.String "T") ]));
  eqs "ref_title name fallback" "n"
    (Properties_data.ref_title (wmap [ ("block/name", Wire.String "n") ]));
  check "ref_dbid"
    (Properties_data.ref_dbid (wmap [ ("db/id", Wire.Int 8) ]) = Some 8);
  eqs "value_display int" "4" (Properties_data.value_display (Wire.Int 4));
  eqs "value_display float int" "3"
    (Properties_data.value_display (Wire.Float 3.0));
  eqs "value_display set join" "a, b"
    (Properties_data.value_display
       (Wire.Set [ Wire.String "a"; Wire.String "b" ]));
  eqs "value_display tagged" "x"
    (Properties_data.value_display
       (Wire.Tagged ("t", Wire.String "x")));
  eqs "value_display kw" "a/b"
    (Properties_data.value_display (Wire.kw "a/b"));
  check "value_empty_p nil" (Properties_data.value_empty_p Wire.Nil);
  check "value_empty_p blank"
    (Properties_data.value_empty_p (Wire.String "  "));
  check "value_empty_p seq"
    (Properties_data.value_empty_p (Wire.Array []));
  check "value_empty_p no"
    (not (Properties_data.value_empty_p (Wire.Int 0)));
  let placeholder = wmap [("db/id", Wire.Int 11);
    ("db/ident", Wire.kw "logseq.property/empty-placeholder")] in
  List.iter (fun value -> check "Canonical cleared property values render empty"
    (Properties_data.value_empty_p value))
    [Wire.kw "logseq.property/empty-placeholder"; placeholder;
     Wire.Tagged ("datascript/Entity", placeholder); Wire.Set [placeholder];
     Wire.Array [Wire.kw "logseq.property/empty-placeholder";placeholder]];
  check "A real value beside an empty marker must remain visible"
    (not (Properties_data.value_empty_p (Wire.Set [placeholder;Wire.String "value"])))

let test_props_data4 () =
  (* positioned_rows unwraps value entities and builds display rows *)
  let blk =
    wmap
      [ ( "block.temp/positioned-properties"
        , wmap
            [ ( "logseq.property.ui-position/properties"
              , Wire.Array
                  [ wmap [ ("db/ident", Wire.kw "user.prop/x") ]
                  ; wmap [ ("db/ident", Wire.kw "user.prop/y") ] ] ) ] )
      ; ( "user.prop/x"
        , wmap
            [ ("db/id", Wire.Int 1)
            ; ("logseq.property/value", Wire.String "inner") ] )
      ; ("user.prop/y", Wire.Int 2) ]
  in
  let rows =
    Properties_data.positioned_rows blk
      "logseq.property.ui-position/properties"
  in
  eqi "positioned_rows count" 2 (List.length rows);
  check "positioned_rows value unwrap"
    (Wire.get (List.hd rows) "property-id"
     = Some (Wire.kw "user.prop/x")
    && Wire.get (List.hd rows) "value" = Some (Wire.String "inner")
    && Wire.get (List.nth rows 1) "value" = Some (Wire.Int 2));
  check "positioned_rows missing pos"
    (Properties_data.positioned_rows blk "nope" = []);
  check "positioned_rows no positioned"
    (Properties_data.positioned_rows (wmap []) "x" = []);
  (* split_display *)
  let rows_w, hid =
    Properties_data.split_display
      (wmap
         [ ("full-properties", Wire.Array [ Wire.Int 1 ])
         ; ("hidden-properties", Wire.List [ Wire.Int 2 ]) ])
  in
  check "split_display" (rows_w = [ Wire.Int 1 ] && hid = [ Wire.Int 2 ])

(* ---- Properties_value pure helpers ---- *)

let test_props_value () =
  check "parse_date" (Properties_value.parse_date "2026-09-27" = Some 20260927);
  check "parse_date bad" (Properties_value.parse_date "27/9" = None);
  check "parse_date pad" (Properties_value.parse_date "2026-9-27" = None);
  check "ms_of_value int" (Properties_value.ms_of_value (Wire.Int 5) = Some 5.);
  check "ms_of_value no" (Properties_value.ms_of_value (Wire.String "x") = None);
  (* journal-day map -> the day itself, no tz round-trip *)
  check "ymd_of_datetime_value journal-day"
    (Properties_value.ymd_of_datetime_value
       (wmap [ ("block/journal-day", Wire.Int 20260927) ])
    = Some (2026, 9, 27));
  check "ymd_of_datetime_value none"
    (Properties_value.ymd_of_datetime_value (wmap []) = None)

let test_props_value2 () =
  let mkchoice classes =
    wmap
      ([ ("db/id", Wire.Int 9) ]
       @ (match classes with
          | [] -> []
          | cs ->
              [ ( "logseq.property/choice-classes"
                , Wire.Array
                    (List.map
                       (fun id -> wmap [ ("db/id", Wire.Int id) ])
                       cs) ) ]))
  in
  (* unscoped choice is always visible (unless excluded) *)
  check "choice unscoped"
    (Properties_value.choice_visible (mkchoice []) [ 1; 2 ] []);
  check "choice scoped hit"
    (Properties_value.choice_visible (mkchoice [ 2 ]) [ 1; 2 ] []);
  check "choice scoped miss"
    (not (Properties_value.choice_visible (mkchoice [ 3 ]) [ 1; 2 ] []));
  check "choice excluded"
    (not (Properties_value.choice_visible (mkchoice []) [ 1; 2 ] [ 9 ]));
  (* closed value icon: icon entity id, else empty-placeholder dash *)
  let v =
    wmap
      [ ( "logseq.property/icon"
        , wmap [ ("id", Wire.String "icn") ] ) ]
  in
  eq "closed_value_icon_id" (Some "icn")
    (Properties_value.closed_value_icon_id v)
    (function
      | Some s -> s
      | None -> "none");
  eq "closed_value_icon_id placeholder" (Some "line-dashed")
    (Properties_value.closed_value_icon_id
       (wmap [ ("db/ident", Wire.kw "logseq.property/empty-placeholder") ]))
    (function
      | Some s -> s
      | None -> "none");
  check "closed_value_icon_id bare kw"
    (Properties_value.closed_value_icon_id
       (Wire.kw "logseq.property/empty-placeholder")
     = Some "line-dashed");
  check "closed_value_icon_id none"
    (Properties_value.closed_value_icon_id (wmap []) = None)

(* ---- Runtime.scan_gate — doc-scan coalescing (perf regression) ---- *)

let test_scan_gate () =
  let g = Runtime.scan_gate () in
  let iv = Runtime.scan_gate_interval in
  (* first structural generation always scans immediately *)
  Runtime.scan_gate_note_structural g;
  check "gate structural immediate"
    (Runtime.scan_gate_should g ~gen:1 ~now:0.);
  Runtime.scan_gate_mark g ~gen:1 ~now:0.;
  (* prop-only generations inside the interval coalesce *)
  check "gate prop same gen skipped"
    (not (Runtime.scan_gate_should g ~gen:1 ~now:iv));
  check "gate prop burst coalesced"
    (not (Runtime.scan_gate_should g ~gen:2 ~now:(iv -. 0.01)));
  check "gate prop burst still coalesced"
    (not (Runtime.scan_gate_should g ~gen:5 ~now:(iv -. 0.001)));
  (* past the interval the latest generation scans once *)
  check "gate prop after interval runs"
    (Runtime.scan_gate_should g ~gen:5 ~now:(iv +. 0.01));
  Runtime.scan_gate_mark g ~gen:5 ~now:(iv +. 0.01);
  (* structural flag forces a scan even inside the interval *)
  Runtime.scan_gate_note_structural g;
  check "gate structural inside interval"
    (Runtime.scan_gate_should g ~gen:6 ~now:(iv +. 0.02));
  Runtime.scan_gate_mark g ~gen:6 ~now:(iv +. 0.02);
  (* mark cleared the flag — next prop-only gen waits again *)
  check "gate flag cleared by mark"
    (not (Runtime.scan_gate_should g ~gen:7 ~now:(iv +. 0.03)));
  check "gate stale gen + old time"
    (Runtime.scan_gate_should g ~gen:7 ~now:1000.)

(* ---- shared pure helpers (batch 3a): Unicode/date/format/conversion/
   ordering invariants — the same assertions run natively via
   test/contracts/helper_scenarios.ml ---- *)

let test_pure_helpers () =
  let submenu_corridor child_bounds point =
    Popups_view.cm_submenu_corridor_contains ~side:"right" ~child_bounds
      ~leave:(150., 115.) ~point
  in
  check "submenu safe travel follows child bounds"
    (submenu_corridor (300., 100., 240., 300.) (230., 150.)
     && not (submenu_corridor (300., 100., 240., 300.) (150., 250.))
     && not (submenu_corridor (300., 100., 240., 300.) (390., 150.))
     && submenu_corridor (420., 100., 240., 300.) (390., 150.));
  (* Fuzzy: Unicode normalization on the shared path *)
  check "fuzzy nfkc fullwidth"
    (Fuzzy.fuzzy_search ~extract:Fun.id ~limit:9 [ "full-width"; "x" ]
       {js|ＦＵＬＬ|js}
     = [ "full-width" ]);
  check "fuzzy accent fold nfc->nfd text"
    (Fuzzy.fuzzy_search ~extract:Fun.id ~limit:9 [ {js|café menu|js}; "x" ]
       {js|café|js}
     = [ {js|café menu|js} ]);
  check "fuzzy accent fold nfd query"
    (Fuzzy.fuzzy_search ~extract:Fun.id ~limit:9 [ {js|café menu|js}; "x" ]
       {js|café|js}
     = [ {js|café menu|js} ]);
  eqs "fuzzy lowercase dotted-i" "i\xCC\x87" (Fuzzy.lowercase "İ");
  eqs "fuzzy lowercase sigma final" "ας" (Fuzzy.lowercase "ΑΣ");
  eqs "fuzzy clean_str unicode" "abcé" (Fuzzy.clean_str "A[B]C é");
  eqs "fuzzy search_normalize folds accent" "cafe"
    (Fuzzy.search_normalize "café");
  eqs "fuzzy search_normalize fullwidth" "ABC"
    (Fuzzy.search_normalize "ＡＢＣ");

  (* Dates: journal title/day invariants (pure — no clock) *)
  eqs "journal ymd" "Sep 27th, 2026" (Dates.journal_title_ymd ~y:2026 ~m:9 ~d:27);
  eqs "journal ymd 1st" "Jan 1st, 2026" (Dates.journal_title_ymd ~y:2026 ~m:1 ~d:1);
  eqs "journal ymd 2nd" "Jan 2nd, 2026" (Dates.journal_title_ymd ~y:2026 ~m:1 ~d:2);
  eqs "journal ymd 3rd" "Jan 3rd, 2026" (Dates.journal_title_ymd ~y:2026 ~m:1 ~d:3);
  eqs "journal ymd 4th" "Jan 4th, 2026" (Dates.journal_title_ymd ~y:2026 ~m:1 ~d:4);
  eqs "journal ymd 11th" "Mar 11th, 2026" (Dates.journal_title_ymd ~y:2026 ~m:3 ~d:11);
  eqs "journal ymd 12th" "Mar 12th, 2026" (Dates.journal_title_ymd ~y:2026 ~m:3 ~d:12);
  eqs "journal ymd 13th" "Mar 13th, 2026" (Dates.journal_title_ymd ~y:2026 ~m:3 ~d:13);
  eqs "journal ymd 21st" "Mar 21st, 2026" (Dates.journal_title_ymd ~y:2026 ~m:3 ~d:21);
  eqs "journal ymd 22nd" "Mar 22nd, 2026" (Dates.journal_title_ymd ~y:2026 ~m:3 ~d:22);
  eqs "journal ymd 23rd" "Mar 23rd, 2026" (Dates.journal_title_ymd ~y:2026 ~m:3 ~d:23);
  check "journal parts roundtrip"
    (Dates.journal_title_parts "Sep 27th, 2026" = Some (27, 9, 2026));
  check "journal parts rejects bad month"
    (Dates.journal_title_parts "Foo 1st, 2026" = None);
  check "journal parts rejects bad suffix"
    (Dates.journal_title_parts "Sep 27xx, 2026" = None);
  check "is_journal_title" (Dates.is_journal_title "Sep 27th, 2026");
  check "is_journal_title rejects plain" (not (Dates.is_journal_title "notes"));

  (* Sprintf: formatting invariants + fail-fast on unsupported directives *)
  eqs "sprintf basic" "a-1" (Sprintf.sprintf "%s-%d" "a" 1);
  eqs "sprintf width" "    7" (Sprintf.sprintf "%5d" 7);
  eqs "sprintf left" "7    " (Sprintf.sprintf "%-5d" 7);
  eqs "sprintf zero-pad" "00007" (Sprintf.sprintf "%05d" 7);
  eqs "sprintf hex" "ff" (Sprintf.sprintf "%x" 255);
  eqs "sprintf HEX" "FF" (Sprintf.sprintf "%X" 255);
  eqs "sprintf float" "3.14" (Sprintf.sprintf "%.2f" 3.14159);
  eqs "sprintf pct" "%" (Sprintf.sprintf "%%");
  eqs "sprintf arg-width" "   42" (Sprintf.sprintf "%*d" 5 42);
  check "sprintf unsupported fails"
    (try ignore (Sprintf.sprintf "%t" (fun _ -> "")); false
     with Invalid_argument _ -> true);

  (* Icons: canonical application assets, SVG and data URI encoding. *)
  eqs "kebab camel" "arrow-right" (Icons.kebab "arrowRight");
  eqs "kebab space" "arrow-right" (Icons.kebab "arrow right");
  eqs "kebab leading" "x" (Icons.kebab "-x");
  check "check uses the application Tabler asset" (Icons.name_ref "check" = `app "check");
  List.iter (fun (kind,name) ->
    check ("toast uses the reference Tabler status icon: " ^ kind)
      (Toasts_view.toast_icon kind = `app name))
    ["success","circle-check";"warning","alert-circle";
     "error","circle-x";"info","info-circle"];
  check "app name kebabed"
    (Icons.name_ref "arrowRightCircle" = `app "arrow-right-circle");
  check "is_filled" (Icons.is_filled "star-filled");
  check "is_filled neg" (not (Icons.is_filled "star"));
  eqs "svg children"
    "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"24\" \
     height=\"24\" viewBox=\"0 0 24 24\" fill=\"none\" \
     stroke=\"currentColor\" stroke-width=\"2\" stroke-linecap=\"round\" \
     stroke-linejoin=\"round\" class=\"tabler-icon tabler-icon-x\"><path \
     d=\"M0 0\"></path></svg>"
    (Icons.svg_of_children ~size:24. "x" [ ("path", [ ("d", "M0 0") ]) ]);
  check "data uri encodes svg"
    (Icons.data_uri_of_svg "<svg a=\"b\">"
     = "data:image/svg+xml,%3Csvg%20a%3D%22b%22%3E");
  check "data uri utf8 + unreserved"
    (Icons.encode_uri_component "é!~*'()"
     = "%C3%A9!~*'()");

  (* Sdk_convert: object ordering + content/fullTitle aliasing *)
  let wj w = Sdk_convert.wire_to_string w in
  eqs "json order + alias appended"
    "{\"uuid\":\"u\",\"title\":\"T\",\"content\":\"T\",\"fullTitle\":\"T\"}"
    (wj
       (wmap
          [ "block/uuid", Wire.String "u"
          ; "block/title", Wire.String "T" ]));
  eqs "json existing content keeps slot"
    "{\"title\":\"T\",\"uuid\":\"u\",\"content\":\"T\",\"fullTitle\":\"T\"}"
    (wj
       (wmap
          [ "block/title", Wire.String "T"
          ; "block/uuid", Wire.String "u"
          ; "block/content", Wire.String "OLD" ]));
  eqs "json user fullTitle wins"
    "{\"uuid\":\"u\",\"title\":\"T\",\"fullTitle\":\"mine\",\"content\":\"T\"}"
    (wj
       (wmap
          [ "block/uuid", Wire.String "u"
          ; "block/title", Wire.String "T"
          ; "block/fullTitle", Wire.String "mine" ]));
  (* ref reduction: maps with db/id collapse under kept-ns + tags keys *)
  let refw =
    wmap
      [ "block/tags", Wire.Map [ Wire.kw "db/id", Wire.Int 7 ]
      ; "block/other", Wire.Map [ Wire.kw "db/id", Wire.Int 8 ]
      ; "logseq.property/x", Wire.Map [ Wire.kw "db/id", Wire.Int 9 ] ]
  in
  let j = Sdk_convert.result_json_of_wire refw in
  check "tags ref collapses"
    ((match Json.get "tags" j with Some v -> Json.as_number v = Some 7. | None -> false));
  (* block/other is a qualified block-ns key -> not reduced; the inner
     map's db ns is unkept so the id key is json-named *)
  check "qualified block-ns ref stays map"
    (match Json.get "other" j with
        Some o -> Json.get "id" o |> Option.map Json.as_number = Some (Some 8.)
      | None -> false);
  check "kept-ns ref collapses"
    ((match Json.get ":logseq.property/x" j with Some v -> Json.as_number v = Some 9. | None -> false));

  (* Icon_picker_names: the compiled-in table is populated *)
  check "icon names populated"
    (Array.length (Icon_picker_names.items ()) > 1000);
  check "icon names are (display, kebab) pairs"
    (let d, k = (Icon_picker_names.items ()).(0) in
     String.length d > 0 && String.length k > 0);
  check "stored picker ids resolve to the original registry names"
    (Array.for_all
       (fun (display, name) ->
         Icons.app_ref_of_id (Icon_picker.icon_id display) = `app name)
       (Icon_picker_names.items ()));
  check "unlisted icon ids still use kebab case"
    (Icons.app_ref_of_id "customExtensionIcon" = `app "custom-extension-icon");

  (* Version: generated once, populated *)
  check "version app set" (String.length Version.app > 0);
  ()

let test_delta_merge_sibling_order () =
  let module D = Page_delta in
  let child uuid order = { (block uuid uuid) with Model.block_order = Some order } in
  let a = child "a" "a1" and d = child "d" "a1" and z = child "z" "z1" in
  let deleted = child "deleted" "a0" and removed = child "removed" "a0" in
  let old_c = child "c" "a0" and new_c = child "c" "z9" in
  let p : D.parsed =
    { rev = 1; canon = D.SMap.empty; deleted = D.SSet.singleton "deleted";
      affected = []; patches = D.SMap.singleton "page"
        { D.base_rev = 0; remove = D.SSet.singleton "removed"; upsert = ["c", "a1"] } } in
  let canon_nodes = Hashtbl.create 1 and idx_nodes = Hashtbl.create 1 in
  Hashtbl.add canon_nodes "c" new_c;
  Hashtbl.add idx_nodes "c" old_c;
  List.iter (fun (label, children) ->
    let env : D.env =
      { p; destinations = D.destinations p; canon_nodes; idx_nodes; consumed = Hashtbl.create 1; failed = false } in
    let updated = D.splice_children env (Some "page") children 1 in
    check ("delta merges " ^ label ^ " siblings by patch order and UUID")
      (not env.failed && Hashtbl.mem env.consumed "page"
       && List.map (fun (block : Model.block) -> block.block_uuid, block.block_order) updated
          = [Some "a", Some "a1"; Some "c", Some "z9"; Some "d", Some "a1"; Some "z", Some "z1"]))
    ["sorted", [old_c; deleted; removed; a; d; z];
     "unsorted", [d; old_c; z; deleted; a; removed]];
  let env : D.env = {p; destinations = D.destinations p; canon_nodes; idx_nodes;
    consumed = Hashtbl.create 1; failed = false} in
  let misplaced = {a with Model.block_children = [old_c; deleted; d]} in
  check "A committed move removes the optimistic child under a different parent"
    (match D.splice_children env (Some "page") [misplaced] 1 with
     | [parent; moved] -> moved.Model.block_uuid = Some "c"
         && List.map (fun b -> b.Model.block_uuid) parent.block_children = [Some "d"]
     | _ -> false)

let test_coalesced_root_insertions () =
  let module D = Page_delta in
  let pair uuid order = Wire.Array [Wire.Uuid uuid; Wire.String order] in
  let block_wire uuid order =
    Wire.Map [Wire.kw "block/uuid", Wire.Uuid uuid;
              Wire.kw "block/title", Wire.String uuid;
              Wire.kw "block/order", Wire.String order] in
  let delta ?(root = "journal") ?(remove = []) base rev uuid order =
    Wire.Map [Wire.kw "rev", Wire.Int rev; Wire.kw "deleted", Wire.Map [];
      Wire.kw "blocks", Wire.Map [Wire.Uuid root, block_wire root "a0";
                                   Wire.Uuid uuid, block_wire uuid order];
      Wire.kw "children", Wire.Map [Wire.Uuid root, Wire.Map
        [Wire.kw "base-rev", Wire.Int base; Wire.kw "remove", Wire.Array remove;
         Wire.kw "upsert", Wire.Array [pair uuid order]]]] in
  let apply old wire =
    let p = Option.get (D.parse wire) in
    let env : D.env = {p; destinations = D.destinations p; idx_nodes = Hashtbl.create 8; canon_nodes = Hashtbl.create 8;
      consumed = Hashtbl.create 8; failed = false} in
    List.iter (fun (b : Model.block) -> Hashtbl.add env.idx_nodes (Option.get b.block_uuid) b) old;
    D.SMap.iter (fun uuid wire -> Hashtbl.add env.canon_nodes uuid (Decode.block_of_wire wire)) p.canon;
    let rows = D.renumber_tree (D.splice_children env (Some "journal") old 1) in
    check "Membership splice remains valid" (not env.failed);
    rows in
  let first = delta 1_201 1_203 "new-1" "b0" in
  let second = delta 1_203 1_205 "new-2" "b1" in
  let initial = [ {(block "start" "Start") with Model.block_order = Some "a0"};
    block "new-1" ""; block "new-2" "";
    {(block "end" "End") with Model.block_order = Some "c0";
       block_children = [block "nested" "Nested"]} ] in
  (match D.coalesce_root_insertions ~is_root:(String.equal "journal") [first; second; second] with
  | Some (combined, revs) ->
      check "Duplicate confirmation is counted once" (revs = [1_203; 1_205]);
      check "Combined and sequential canonical rows agree"
        (apply initial combined = List.fold_left apply initial [first; second])
  | None -> check "Consecutive root insertions combine" false);
  List.iter (fun incompatible ->
    check "Non-composable confirmation sequence stays separate"
      (D.coalesce_root_insertions ~is_root:(String.equal "journal") [first; incompatible] = None))
    [delta 1_204 1_205 "new-2" "b1";
     delta ~root:"other" 1_203 1_205 "new-2" "b1";
     delta ~remove:[pair "start" "a0"] 1_203 1_205 "new-2" "b1";
     delta 1_203 1_205 "new-1" "b1"]

let test_delta_auto_heading () =
  let module D = Page_delta in
  let heading = { (block "heading" "Original") with Model.block_heading = Some `Auto;
    block_level = 3 } in
  let nested = { (block "nested" "Nested") with Model.block_level = 2;
    block_children = [heading] } in
  let parent = { (block "parent" "Parent") with Model.block_children = [nested] } in
  let canon_nodes = Hashtbl.create 2 in
  Hashtbl.add canon_nodes "nested" {nested with block_children = []; block_level = 1};
  Hashtbl.add canon_nodes "heading" {heading with block_title = "Edited"; block_level = 1};
  let p : D.parsed = {rev=1;canon=D.SMap.empty;deleted=D.SSet.empty;
    affected=[];patches=D.SMap.empty} in
  let env : D.env = {p;destinations=D.destinations p;canon_nodes;
    idx_nodes=Hashtbl.create 0;consumed=Hashtbl.create 1;failed=false} in
  let updated = D.splice_children env (Some "page") [parent] 1 in
  check "An edit without wire levels preserves nested Auto Heading depth"
    (match updated with
     | [{Model.block_children = [{block_children = [b]; _}]; _}] ->
         b.block_title = "Edited" && Model.heading_level b = Some 4
     | _ -> false);
  let embed = { (block "embed" "") with Model.block_link = Some 41;
    block_embed_children = [heading] } in
  check "A linked heading replaces its host at the same depth during a delta"
    (match D.splice_children env None [embed] 2 with
     | [{block_embed_children=[target]; _}] -> Model.heading_level target = Some 3
     | _ -> false)

let test_delta_preserves_embed_children () =
  let module D = Page_delta in
  List.iter (fun membership ->
    let old = block "embed-target" "" in
    let child = block "linked-child" "Embedded content" in
    let canonical = {old with Model.block_link=Some 197;
      block_embed_children=[child]} in
    let canon_nodes=Hashtbl.create 1 and idx_nodes=Hashtbl.create 1 in
    Hashtbl.add canon_nodes "embed-target" canonical;
    Hashtbl.add idx_nodes "embed-target" old;
    let p : D.parsed = {rev=1;canon=D.SMap.empty;deleted=D.SSet.empty;
      affected=[];patches=(if membership then D.SMap.singleton "page"
        {D.base_rev=0;remove=D.SSet.empty;upsert=["embed-target","a1"]}
        else D.SMap.empty)} in
    let env : D.env = {p;destinations=D.destinations p;canon_nodes;idx_nodes;consumed=Hashtbl.create 1;failed=false} in
    let updated = D.splice_children env (Some "page") [old] 1 in
    check ("delta preserves loaded children when an existing UUID becomes an embed: "
      ^ string_of_bool membership)
      (match updated with
       | [b] -> b.Model.block_uuid=old.Model.block_uuid
           && b.Model.block_link=Some 197
           && List.map (fun c -> c.Model.block_uuid, c.Model.block_title)
                (Editor_state.children_of b)=[child.Model.block_uuid, child.Model.block_title]
       | _ -> false)) [false;true]

let test_delta_recursive_embed () =
  let module D = Page_delta in
  let own_child = block "own-child" "Original child" in
  let source = { (block "source-parent" "Source") with Model.block_db_id = Some 213 } in
  let link = { (block "page-link" "Page link") with Model.block_link = Some 207;
    block_children = [own_child] } in
  let page_root = { (block "source-page" "Source page") with Model.block_db_id = Some 207;
    block_children = [{source with Model.block_children = [link]}] } in
  let canonical = {link with Model.block_embed_children = [page_root]} in
  let occurrence uuid = { (block uuid "") with Model.block_link = Some 213;
    block_embed_children = [source] } in
  List.iter (fun (name, upsert, failed) ->
    let p : D.parsed = {rev=1;canon=D.SMap.empty;deleted=D.SSet.empty;affected=[];
      patches=D.SMap.singleton "source-parent" {D.base_rev=0;remove=D.SSet.empty;upsert}} in
    let canon_nodes = Hashtbl.create 1 and idx_nodes = Hashtbl.create 1 in
    Hashtbl.add canon_nodes "page-link" canonical;
    Hashtbl.add idx_nodes "source-parent" source;
    let env : D.env = {p;destinations=D.destinations p;canon_nodes;idx_nodes;consumed=Hashtbl.create 1;failed=false} in
    let updated = D.splice_children env (Some "host")
      [occurrence "first"; occurrence "second"] 1 in
    let valid (outer : Model.block) = match outer.block_embed_children with
      | [root] -> (match root.block_children with
        | [] -> upsert = [] || failed
        | [moved] when not failed -> (match moved.block_embed_children with
          | [page] -> (match page.block_children with
            | [parent] -> (match parent.block_children with
              | [loop] -> loop.block_uuid = link.block_uuid
                  && loop.block_embed_children = []
                  && List.map (fun (b : Model.block) -> b.block_uuid, b.block_title)
                       loop.block_children = [own_child.block_uuid, own_child.block_title]
              | _ -> false)
            | _ -> false)
          | _ -> false)
        | _ -> false)
      | _ -> false in
    check ("Page deltas bound recursive embeds without dropping sibling occurrences: " ^ name)
      (env.failed = failed
       && List.map (fun (b : Model.block) -> b.block_uuid) updated = [Some "first";Some "second"]
       && List.for_all valid updated))
    ["moved", ["page-link","a1"], false; "empty", [], false;
     "missing", ["missing","a1"], true]

let test_notion () =
  let csv = Notion_csv.to_markdown in
  let expect label input expected =
    check ("Notion CSV " ^ label) (csv input = expected)
  in
  expect "quoted commas, newlines and escaped quotes"
    "Name,Notes\r\nA,\"One, two\r\nNext \"\"line\"\"\"\r\n"
    "- A\n\t- Notes: One, two\n\t  Next \"line\"\n";
  expect "empty values and trailing columns"
    "Name,Tags,Due\nA,,Friday\nB,,"
    "- A\n\t- Due: Friday\n- B\n";
  expect "Unicode after a byte order mark"
    ({js|﻿Name,Owner|js} ^ "\n" ^ {js|中,😀|js}) ("- " ^ {js|中|js} ^ "\n\t- Owner: " ^ {js|😀|js} ^ "\n");
  List.iter (fun input ->
      check ("Reject malformed CSV: " ^ input)
        (try ignore (csv input); false with Invalid_argument _ -> true))
    [""; "Name, ,Notes"; "Name\n\"a"; "Name\n\"a\"x"; "Name\na,extra"; "Name,B\na"; "Name\na\"x"];
  let zip = Zip.build ["First.md", "One"; "Second.md", "Two"] in
  let marker = "PK\003\004" in
  let first = Option.get (Str_util.index_of zip "PK\001\002") in
  let second = Option.get (Str_util.index_from zip (first + 1) "PK\001\002") in
  let broken = String.sub zip 0 second ^ marker ^ String.sub zip (second + 4) (String.length zip - second - 4) in
  let oversized = Bytes.of_string zip in
  Bytes.set oversized (first + 45) '\128';
  check "Web ZIP reader rejects local offsets beyond its integer range"
    (try ignore (Zip.entries (Bytes.to_string oversized)); false with Invalid_argument _ -> true);
  check "Notion refuses an incomplete directory even with a readable first page"
    (try ignore (Zip.checked_entries broken); false with Invalid_argument _ -> true)

let test_roam () =
  let parse = Roam_import.parse ~builtins:[] in
  List.iter (fun (label, source) ->
      check ("Reject Roam " ^ label)
        (try ignore (parse source); false with Invalid_argument _ -> true))
    ["invalid JSON", "{";
     "empty graph", "[]";
     "non-page data", {|[{"uid":"x"}]|};
     "blank page title", {|[{"title":"  "}]|};
     "duplicate page", {|[{"title":"A"},{"title":"A"}]|};
     "duplicate uid", {|[{"title":"A","uid":"x","children":[{"string":"B","uid":"x"}]}]|};
     "malformed children", {|[{"title":"A","children":null}]|};
     "invalid time", {|[{"title":"A","edit-time":"yesterday"}]|}];
  let data = parse {|[{"title":"A","children":[{"string":"((missing)) {{[[DONE]]}}"}]}]|} in
  let first x k = List.hd (Wire.elems (Option.get (Wire.get x k))) in
  let block = first (first data "pages-and-blocks") "blocks" in
  check "Roam preserves unresolved references and inline macro text"
    (Wire.map_get_string block "block/title" = Some "((missing)) {{[[DONE]]}}")

let test_workflowy () =
  let outline text children = { Workflowy_import.text; note = None; complete = false; children } in
  let convert = Workflowy_import.convert ~title:"Notes" in
  let data = convert [outline "" [outline "<b>Deep</b> & <i>nested</i>" []]] in
  let items x key = Wire.elems (Option.get (Wire.get x key)) in
  let page = List.hd (items data "pages-and-blocks") in
  let root = List.hd (items page "blocks") in
  let child = List.hd (items root "build/children") in
  check "Workflowy keeps unnamed parents and inline emphasis"
    (Wire.map_get_string child "block/title" = Some "<b>Deep</b> & <i>nested</i>");
  check "An empty Workflowy outline cannot create a graph"
    (try ignore (convert []); false with Invalid_argument _ -> true)

let test_chat_registration () =
  let id = "040c13cc-2240-425b-8c71-f204940812ff" in
  let page = "[[" ^ id ^ "]]" in
  let display = Chats_graph.display ~lookup:(fun key -> if key = id then Some "Tasks" else None) in
  let long = String.make 8192 'x' ^ " " in
  check "Chats matches backticks only inside a paragraph"
    (display ("`open\n\n" ^ page ^ "\n\nclose`") = "`open\n\n[[Tasks]]\n\nclose`");
  let other = "040c13cc-2240-425b-8c71-f204940812fe" in
  let ref2 = "[[" ^ other ^ "]]" in
  let lookup key = if key = id then Some "Tasks" else if key = other then Some ("My " ^ page) else None in
  check "Chats keeps nested titles when both references occur in prose"
    (Chats_graph.display ~lookup (ref2 ^ page) = "[[My [[Tasks]]]][[Tasks]]");
  check "Chats stops at cyclic titles"
    (Chats_graph.display ~lookup:(fun _ -> Some page) page = "[[" ^ page ^ "]]");
  check "Chats keeps unknown and escaped references literal"
    (display (ref2 ^ "\\" ^ page) = ref2 ^ "\\" ^ page);
  check "Chats resolves references throughout long replies"
    (display (long ^ page ^ long ^ page) = long ^ "[[Tasks]]" ^ long ^ "[[Tasks]]");
  List.iter (fun code ->
    check ("Chats leaves code literal " ^ code)
      (display (code ^ "\n" ^ page) = code ^ "\n[[Tasks]]"))
    ["`" ^ page ^ "`"; "``a`" ^ page ^ "``"; "~~~\n" ^ page ^ "\n~~~"];
  let module C = Chats_client in
  let module J = Js.Json in
  let sent = ref None in
  let write cmd = sent := cmd in
  let worker : C.worker = {provider=ChatGPT; write; pending=None} in
  let login () =
    Hashtbl.add C.workers ChatGPT worker;
    let cancel = C.sign_in ChatGPT "" ignore in
    Option.get !sent, cancel in
  let register reconsent =
    let request, cancel = login () in
    C.handle worker (Some (C.obj ["type", J.string "registration"; "id", C.field "id" request;
      "client", J.string "client"; "subject", J.string "user"; "reconsent", J.boolean reconsent]));
    cancel ();
    request in
  Platform.local_storage_set "chats.host" "test-host";
  let failed_exchange client =
    let request, _ = login () in
    let id = C.field "id" request in
    C.handle worker (Some (C.obj ["type", J.string "clientIssued"; "id", id;
      "client", J.string client]));
    C.handle worker (Some (C.obj ["type", J.string "error"; "id", id;
      "reason", J.string "sign-in-exchange"])) in
  failed_exchange "client";
  check "A rejected exchange leaves the verified registration untouched"
    (Platform.local_storage_get C.registration = None);
  let resumed = register true in
  let fields = Option.get (J.decodeObject resumed) in
  check "Chat sign-in retries the issued client without claiming an unverified account"
    (C.str "host" resumed = "test-host" &&
     Js.Dict.get fields "client" = Some (J.string "client") &&
     Js.Dict.get fields "subject" = None);
  check "Verification clears the pending client"
    (Platform.local_storage_get C.pending_client = None);
  failed_exchange "other-client";
  let retry = register false in
  check "Chat sign-in reuses the saved account and asks for missing consent"
    (C.str "client" retry = "client" && C.str "subject" retry = "user"
     && J.decodeBoolean (C.field "reconsent" retry) = Some true);
  let granted, cancel = login () in
  check "Chat sign-in stops requesting consent after approval"
    (C.str "client" granted = "client" &&
     Js.Dict.get (Option.get (J.decodeObject granted)) "reconsent" = None);
  cancel ();
  Platform.local_storage_remove "chats.host";
  Platform.local_storage_remove C.registration

let test_core_plugins () =
  let module C = Core_plugins in
  let module L = Layout_model in
  let off key = { Model.initial with graph_config = Wire.Map [Wire.kw key, Wire.Bool false] } in
  let file : Chats_client.file =
    {filename="log.txt"; mime="text/plain"; data=""; size=600 * 1024} in
  let prompt = [{Chats_graph.role=User; text={js|中😀|js}}] in
  let module D = Chats_draft in
  let module P = Chats_picker in
  let old = {js|中😀[ suffix|js} in
  check "chat references preserve text after the cursor in a Unicode draft"
    (P.mention ~before:old Closed {js|中😀[[notes suffix|js}
     = Some (Mention {prefix={js|中😀|js};suffix=" suffix"}, "notes"));
  check "chat reference search ignores brackets after the edit"
    (List.for_all (fun suffix ->
       let prefix = "Compare " in
       let input fragment = prefix ^ fragment ^ suffix in
       let step before mode text = P.mention ~before:(input before) mode (input text) in
       let next mode before text = match step before mode text with
         | Some (updated, _) -> updated | None -> P.Closed in
       let one = next P.Closed "" "[" in
       let two = next one "[" "[[" in
       match step "[[" two "[[page" with
       | Some (Mention m, "page") -> m.prefix ^ m.suffix = prefix ^ suffix
       | _ -> false) [" with [figure]"; "[figure]"; {js|中😀 [[other]]|js}]);
  check "only an open double bracket starts a chat reference"
    (List.for_all (fun s -> P.mention ~before:"" Closed s = None)
       ["@page"; "name@example.com"; "[one"; "[[closed]]"; "[[first\nsecond"]);
  let paste_prefix = String.make (32 * 1024 - 7) 'x' in
  check "chat paste threshold uses UTF-8 bytes including multibyte characters"
    (D.pasted (paste_prefix ^ "123456") = None &&
     Option.map (fun (f:Ui_services.file) -> f.file_size)
       (D.pasted (paste_prefix ^ {js|中😀|js})) = Some 32768.);
  let m : Chats_client.model =
    {provider=Ollama; slug="text"; name="Text"; pdf=false; vision=false; window=4096} in
  let photo = {file with mime="image/jpeg"} in
  let note = D.citation None "Page" "Context" in
  let first = {D.text=" Original "; files=[photo]; notes=[note]} in
  let update = {D.text="Detail"; files=[photo]; notes=[note]} in
  let combined = D.steer first update in
  let vision = {m with vision=true} in
  check "steering retains both sets of files and avoids duplicate references"
    (combined.text = "Original\n\nDetail" && combined.files = [photo;photo] && combined.notes = [note]);
  check "steering checks file and text budgets across both prompts"
    (D.validate vision (D.steer first {update with files=List.init 8 (fun _ -> photo)}) = Error "chats/file-large"
     && D.validate vision (D.steer first {update with files=[{photo with size=10 * 1024 * 1024}]}) = Error "chats/file-large"
     && D.validate vision {combined with text=String.make Chats_client.text_limit 'a'} = Error "chats/text-large");
  check "model capabilities block incompatible attachments without losing the draft"
    (D.validate m {D.empty with text="Question"; files=[photo]} = Error "chats/unsupported"
     && D.supports {m with vision=true} photo
     && not (D.supports {m with vision=true} {file with mime="application/pdf"}));
  let messages = prompt @ [{Chats_graph.role=Assistant; text="reply"};{role=User; text="More"}] in
  check "chat recall skips assistant messages"
    (D.recall messages 0 = Some "More" && D.recall messages 1 = Some {js|中😀|js} &&
     D.recall messages 2 = None);
  check "Chats counts UTF-8 text against the prompt budget separately from images"
    (not (Chats_client.text_fits prompt [file])
     && Chats_client.text_fits prompt [{file with size=400 * 1024}]
     && Chats_client.text_fits prompt [{file with mime="image/png"}]
     && not (Chats_client.text_fits (prompt @ [{Chats_graph.role=User; text=String.make (512 * 1024 - 6) 'x'}]) []));
  let module Context = Chats_context in
  let ctx = Context.create () in
  let large : Chats_graph.message list = [{role=User; text=String.make (500 * 1024) 'x'}] in
  let history = List.concat (List.init 2 (fun _ ->
    [{Chats_graph.role=User; text="Q"}; {role=Assistant; text=String.make 15000 'y'}])) in
  let plan model history = Context.prepare ctx ~model ~history ~grant:None ~files:[] large in
  check "a small model rejects oversized current input before interrupting a turn"
    (plan m [] = Error "chats/large");
  check "two images can reach a small vision model even with an uncertain image cost"
    (Result.is_ok (Context.prepare ctx ~model:vision ~history:[] ~grant:None ~files:[photo;photo] prompt));
  let cloud = {m with provider=ChatGPT; window=128000} in
  check "a cloud estimate cannot veto a valid provider count"
    (Result.is_ok (Context.prepare ctx ~model:cloud ~history:[] ~grant:None
      ~files:[{file with size=380 * 1024}] prompt));
  check "a large cloud turn can first compact history to meet the byte limit"
    (Result.is_ok (plan cloud history));
  check "provider counting cannot bypass the current turn's byte limit"
    (Context.prepare ctx ~model:cloud ~history:[] ~grant:None ~files:[file] large = Error "chats/large");
  let big = {m with window=200000} in
  check "old history can be compacted to fit the transport budget"
    (not (Chats_client.text_fits (history @ large) []) && Result.is_ok (plan big history));
  Context.measure ctx 300 600;
  check "measured usage calibrates this model's UTF-8 estimate"
    (Context.tokens ctx 300 = 200);
  Context.bind ctx m;
  check "changing models resets usage estimates" (Context.tokens ctx 300 = 100);
  let mixed = String.concat "" (List.init 30 (fun _ -> {js|中😀é|js})) in
  let chunks = Context.batches 32 [{Chats_graph.role=Assistant; text=mixed}] in
  let label = "\nAssistant: " in
  let body s = String.sub s (String.length label) (String.length s - String.length label) in
  check "oversize transcript chunks preserve Unicode scalars and speaker labels"
    (List.length chunks > 1 &&
     List.for_all (fun s -> String.starts_with ~prefix:label s && Chats_client.size s <= 32) chunks &&
     String.concat "" (List.map body chunks) = mixed);
  check "Web exposes only the built-ins it can render"
    (List.map (fun (p : C.plugin) -> p.id) (C.available ()) = [C.Layout; C.Left_sidebar; C.Flashcards; C.Chats]);
  check "Chats can be disabled on web" (not (C.enabled Chats (off "feature/enable-chats?")));
  check "Chat history preserves Unicode text and provider separators"
    (Chats_graph.strip (Chats_graph.prefix "Claude") {js|Claude · 中😀|js} = Some {js|中😀|js});
  check "Chat drafts trim Unicode spaces without changing emoji"
    (Ui_unicode.trim_js_whitespace {js|　👩‍💻 |js} = {js|👩‍💻|js});
  check "Truncating a chat label keeps graphemes intact"
    (Ui_unicode.truncate_utf16 ~preserve_graphemes:true {js|a👩‍💻中|js} (Ui_unicode.utf16_budget 3) = "a");

  let disabled = { (off "feature/enable-left-sidebar?") with left_sidebar_open = true } in
  check "Sidebar can be disabled independently and remembers its open state"
    (not (C.enabled Left_sidebar disabled) && not (Model.sidebar_visible disabled)
     && C.enabled Layout disabled && Model.sidebar_visible {disabled with graph_config = Wire.Map []});
  check "Layout can be disabled without changing card review"
    (not (C.enabled Layout (off "feature/enable-layout?"))
     && C.enabled Flashcards (off "feature/enable-layout?"));
  check "The existing Flashcards preference remains authoritative"
    (not (C.enabled Flashcards (off "feature/enable-flashcards?")));
  check "Core plugins are independent of third-party plugin support"
    (C.enabled Layout (off "feature/enable-plugins?")
     && C.enabled Flashcards (off "feature/enable-plugins?"));
  let layout = L.of_page (L.Page "first") in
  let layout = L.split_leaf layout (L.active layout).focus L.H (L.Terminal "terminal-a") in
  let terminal = (L.active layout).focus in
  let minimized = L.minimize_leaf layout terminal in
  let other = L.open_workspace minimized (L.Terminal "terminal-b") in
  check "A minimized terminal in a different workspace stays alive"
    (List.sort String.compare (C.terminal_ids other) = ["terminal-a"; "terminal-b"]);
  let closed = L.close_workspace other other.active_ws in
  check "Closing a workspace frees only its terminal"
    (C.terminal_ids closed = ["terminal-a"]);
  check "Closing a minimized pane releases its shell"
    (C.terminal_ids (L.close_leaf_real closed terminal) = []);
  let initial = L.of_page (L.Page "unchanged") in
  let opened = L.split_leaf initial (L.active initial).focus L.H C.picker in
  let picker = (L.active opened).focus in
  let selected = L.replace_payload opened picker C.cards in
  check "The chosen plugin replaces its picker without a history entry"
    (not (L.can_back selected picker) && L.leaf_count selected = 2);
  check "Plugin pane payloads round trip with the layout"
    (L.deserialize (L.serialize selected) = Some selected)

let () =
  test_chat_registration ();
  test_core_plugins ();
  test_notion ();
  test_roam ();
  test_workflowy ();
  test_delta_merge_sibling_order ();
  test_coalesced_root_insertions ();
  test_delta_auto_heading ();
  test_delta_preserves_embed_children ();
  test_delta_recursive_embed ();
  test_pure_helpers ();
  Edit_model_test.run ();
  Edit_view_web_test.run ();
  test_move ();
  test_update ();
  test_decode ();
  test_decode2 ();
  test_wire ();
  test_router ();
  test_fuzzy ();
  test_edn ();
  test_update_loaders ();
  test_update_popups ();
  test_update_popups2 ();
  test_dates ();
  test_edn2 ();
  test_fuzzy2 ();
  test_ui_strings ();
  test_block_parse ();
  test_block_parse2 ();
  test_title_refs ();
  test_title_refs2 ();
  test_decode3 ();
  test_decode4 ();
  test_decode5 ();
  test_decode6 ();
  test_editor_state ();
  test_editor_state_rt ();
  test_outliner_ops ();
  test_outliner_ops2 ();
  test_outliner_ops3 ();
  test_outliner_ops4 ();
  test_asset_alignment_menu ();
  test_asset_resize_width ();
  test_outliner_ops5 ();
  test_cmdk_items ();
  test_cmdk_rows ();
  test_cmdk_view ();
  test_cmdk_groups ();
  test_cmdk_cached_filters ();
  test_cmdk_control_arrow_aliases ();
  test_cmdk_result_destinations ();
  test_cmdk_whitespace_escape ();
  test_cmdk_move_shift_return ();
  test_model_delete ();
  test_model_indent ();
  test_model_outdent ();
  test_editor_wire_runs ();
  test_dollar_autopair ();
  test_merge_source ();
  test_sdk_convert ();
  test_sdk_util ();
  test_views_builder ();
  test_views_wire ();
  test_views_db ();
  test_views_state ();
  test_view_tab_order ();
  test_views_query ();
  test_views_table ();
  test_popups_state ();
  test_editor_actions ();
  test_calc_variables ();
  test_calc_error_lines ();
  test_update2 ();
  test_decode_rtc ();
  test_properties_data ();
  test_sidebar_recents ();
  test_sidebar_favorite_order ();
  test_sidebar_state ();
  test_pane_document ();
  test_settings_state ();
  test_cards_state ();
  test_graphs_ops ();
  test_rtc_error ();
  test_boot ();
  test_update3 ();
  test_runtime_nav ();
  test_views_pinned ();
  test_edn3 ();
  test_block_parse3 ();
  test_editor_nearest_link ();
  test_title_refs3 ();
  test_block_source_remount ();
  test_selected_uuids ();
  test_scoped_keyboard_selection ();
  test_retired_embed_selection ();
  test_update_noop ();
  test_decode7 ();
  test_edn3 ();
  test_sdk_convert ();
  test_sdk_convert2 ();
  test_sdk_util ();
  test_sdk_util2 ();
  test_sdk_util3 ();
  test_sdk_util4 ();
  test_sdk_write ();
  test_sdk_write2 ();
  test_sdk_write3 ();
  test_sdk_write4 ();
  test_views_wire ();
  test_views_wire2 ();
  test_views_wire3 ();
  test_views_wire4 ();
  test_views_state ();
  test_views_table ();
  test_views_table2 ();
  test_props_data ();
  test_props_data2 ();
  test_props_data3 ();
  test_props_data4 ();
  test_props_value ();
  test_props_value2 ();
  test_scan_gate ();
  Structure_sync_test.run ();
  (* Drive view tests run their worker-fed assertions on a promise tick;
     the summary + exit must wait for that stage. The parity suite runs
     first: it mounts its own app session and cleans up on its own drain
     stage, so it does not depend on the shared drive mount. *)
  let rec run_stages = function
    | [] ->
        (* The drive mount and its deferred assertions have finished. *)
        test_editor_cmds ()
    | stage :: rest -> stage ~finish:(fun () -> run_stages rest)
  in
  run_stages
    [ test_zip_asset_exclusions
    ; test_startup_graph_resolution
    ; test_graph_creation_and_open
    ; test_repo_config_restore_fallback
    ; test_config_mutation_recovery
    ; Ui_dom_web_regression_test.backup_pruning
    ; Ui_dom_web_regression_test.worker_call_lifetime
    ; Ui_dom_web_regression_test.desktop_create_reservation
    ; Ui_dom_web_regression_test.page_rename_route
    ; Theme_web_test.custom_css_graph_switch
    ; test_page_delta_cyclic_embed_source
    ; test_embedded_undo
    ; test_embedded_enter
    ; test_annotation_writes
    ; test_web_sqlite_export_save_picker
    ; test_user_token_lifecycle
    ; test_page_home_config_updates
    ; test_rtc_start_ordering
    ; test_rtc_start_readiness_gate
    ; test_remote_graph_account_isolation
    ; test_rtc_upload_graph_flow
    ; test_collaborator_member_requests
    ; test_transfer_operation_mutex
    ; test_favorite_atomic_mutations
    ; test_sdk_search_page_filter
    ; test_cards_retry
    ; test_shared_card_grade
    ; test_cmdk_filter_dispatch
    ; test_cmdk_search_completion
    ; test_cmdk_enter_pending
    ; test_cmdk_block_reveal
    ; test_cmdk_empty_page_url
    ; Parity_drive_test.run
    ; Test_drive.run
    ; (fun ~finish -> Handbook_scenarios.run ~check; Test_drive_sidebar.run ~finish)
    ; Bug_report_drive.run
    ; Handbook_drive.run
    ; (fun ~finish -> Views_drive.run ~session:(Test_drive.s ()) ~finish)
    ]
