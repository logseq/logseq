module Lui_text = Host_platform.Text

open Lui_protocol

let () =
  Native_code_runtime.install ();
  Option.iter (fun dir -> Host_platform.register_font_directories [dir])
    (Sys.getenv_opt "LOGSEQ_NATIVE_FONT_DIR")

let check message condition = if not condition then failwith message

let set_structure_gate_pending pending =
  if pending then
    Editor_state.structure_owner := Some
      { Editor_state.structure_token = ref ()
      ; Editor_state.structure_completion = Js.Promise.resolve ()
      ; Editor_state.structure_phase = Editor_state.Structure_committing
      }
  else Editor_state.structure_owner := None

let () =
  let open_caret = Views_view.query_caret_progress ~from:0. ~target:1.
  and close_caret = Views_view.query_caret_progress ~from:1. ~target:0. in
  let halfway = open_caret 50. in
  check "Query caret follows CSS ease-in in both directions"
    (abs_float (halfway -. 0.31536) < 0.001
     && abs_float (close_caret 50. -. (1. -. halfway)) < 0.001);
  check "Query caret completes before the 200ms result fold"
    (open_caret 100. = 1. && close_caret 100. = 0.);
  let reverse = Views_view.query_caret_progress ~from:halfway ~target:0. in
  check "Reversing a query caret continues from the displayed angle"
    (reverse 0. = halfway && reverse 16. < halfway && reverse 32. = 0.);
  let ops = Views_view.query_caret_ops in
  check "Intermediate query caret geometry differs from both endpoints"
    (ops halfway <> ops 0. && ops halfway <> ops 1.)

let () =
  let fields = List.init 90 (fun i ->
    Wire.Keyword ("entry-" ^ string_of_int i), Wire.Int i) in
  let payload = Wire.Array [Wire.Map fields; Wire.Map (List.rev fields)] in
  check "Transit preserves field order and one- and two-digit cache references"
    (Transit.of_string (Transit.to_string payload) = payload);
  check "Transit rejects cache digits beyond the alphabet"
    (try ignore (Transit.of_string {|["^]"]|}); false with Transit.Decode_error _ -> true);
  check "Transit rejects flat maps with a missing value"
    (try ignore (Transit.of_string {|["^ ","key"]|}); false with Transit.Decode_error _ -> true)

let () =
  let initial = Views_state.empty_vstate () in
  let no_matches = { initial with loading=false; data=Views_wire.VGrouped [] } in
  let matches = { no_matches with items_count=2;
    data=Views_wire.VGrouped [{gv=Wire.Nil; grows=["first"; "second"]}] } in
  check "Reference sections are hidden until a nonempty result arrives"
    (not (Views_view.reference_section_visible initial)
     && not (Views_view.reference_section_visible no_matches));
  check "An existing reference section survives a background refresh"
    (Views_view.reference_section_visible matches
     && Views_view.reference_section_visible { matches with loading=true });
  check "A reference filter can be cleared after filtering out all rows"
    (Views_view.reference_section_visible { no_matches with input="filter" })

let () =
  let store = Lui_store.create () in
  List.iter (Lui_store.apply_op store)
    [ CreateNode (1, Root)
    ; CreateNode (2, Box)
    ; InsertChild (1, 2, 0)
    ; SetProp (2, AccessibilityIdentifier, StringValue "sbi-plugin-mark-map/main")
    ; CreateNode (3, Box)
    ; InsertChild (2, 3, 0)
    ; SetProp (3, StyleClass, StringValue "plugin-canvas") ];
  check "Plugin surface export uses the queryable accessibility identifier"
    (Host_export_png.find_plugin_surface_canvas store "mark-map" "main" = Some 3)

let () =
  check
    "The linked LUI SDK lacks menu-trigger background support. Refresh it with \
     deps/ui/scripts/install-opam-deps.sh in the active opam switch and check \
     OCAMLPATH for an older LUI override."
    (property_supported MenuTrigger BackgroundValue)

let () =
  let phases = ref [] in
  let finish = Host_requests.start_accessory (fun () ->
    Host.enqueue (fun () -> phases := "mailbox" :: !phases);
    phases := "initial" :: !phases;
    []) in
  check "An accessory can hand off before any graph reply" (finish () = []);
  check "Startup must drain work queued before the handoff" (!phases = ["mailbox"; "initial"]);
  Host.enqueue (fun () -> phases := "window" :: !phases);
  Host.drain ();
  check "The window owns subsequent input" (!phases = ["window"; "mailbox"; "initial"]);
  let exception Startup_failure in
  let failed = Host_requests.start_accessory (fun () -> raise Startup_failure) in
  check "An initialization failure must reach the window thread"
    (match failed () with exception Startup_failure -> true | _ -> false);
  Host.drain ()

let legacy_auth_fixture =
  {|{"id-token":"fixture-id","access-token":"fixture-access","refresh-token":"fixture-refresh"}|}

let legacy_auth_test_phase phase =
  Native_embed.with_entry_lock (fun () ->
    let requests = Queue.create () in
    Platform.host_request := (fun request -> Queue.add request requests);
    let reply operation status =
      check "Expected one Keychain request" (Queue.length requests = 1);
      let fields = match String.split_on_char '\n' (Queue.take requests) with
        | ["keychain"; payload] -> Yojson.Safe.from_string payload
        | _ -> failwith "Expected a Keychain request" in
      let member key = Yojson.Safe.Util.member key fields in
      check "Legacy recovery must read silently at boot and only create at Login"
        (member "operation" = `String operation && member "interactive" = `Bool false);
      Platform.note_keychain_result (`Assoc
        ["request-id", member "request-id"; "status", `String status]);
      Host.drain () in
    let credential_items = if Sys.win32 then 3 else 1 in
    let replies operation status =
      for _ = 1 to credential_items do reply operation status done in
    ignore (Platform.restore_auth ());
    replies "get" "not-found";
    check "Legacy sign-in must remain eligible until migration succeeds"
      (Platform.has_saved_auth_recovery () = (phase <> "migrated")
       && Queue.is_empty requests);
    match phase with
    | "edit" -> Platform.local_storage_set "theme" "dark"
    | "recover" ->
        check "Preferences must persist before opening Login"
          (Platform.local_storage_get "theme" = Some "dark");
        ignore (Platform.restore_saved_auth ());
        replies "add" "ok";
        check "Recovery must preserve preferences and install the legacy session"
          (Platform.local_storage_get "theme" = Some "dark"
           && Platform.local_storage_get "id-token" = Some "fixture-id")
    | "migrated" ->
        check "Preferences must persist after a completed migration"
          (Platform.local_storage_get "theme" = Some "dark")
    | _ -> invalid_arg "Unknown legacy auth test phase")

let () = match Array.to_list Sys.argv with
  | [_; "--legacy-auth-test"; phase] -> legacy_auth_test_phase phase; exit 0
  | _ -> ()

let () =
  let reference = "[[8fb00cfb-ec54-48e8-8523-323635577438]]" in
  let model = { (Edit_model.create (reference ^ "  following")) with caret = 0 } in
  let target = String.length reference + 2 in
  let moved = Edit_model.move model Next_word_start ~extend:false in
  let selected = Edit_model.move model Next_word_start ~extend:true in
  check "Next word start includes the spaces following a collapsed block reference"
    (moved.caret = target && Edit_model.selection_range selected = Some (0, target))

let () =
  let store = Lui_store.create () in
  let prefix = "Source: " in
  let url = "https://example.com/one-two-three-four-five-six-seven-eight" in
  List.iter (Lui_store.apply_op store)
    [ CreateExtension (1, "logseq-span", "")
    ; SetExtensionProp (1, "style-class", StringValue "block-title-wrap")
    ; SetExtensionProp (1, "line-height", FloatValue 24.)
    ; CreateNode (2, Text); SetProp (2, TextValue, StringValue prefix)
    ; CreateNode (3, Link); SetProp (3, UrlValue, StringValue url)
    ; SetProp (3, StyleClass, StringValue "external-link")
    ; SetProp (3, TextDecoration, StringValue "underline")
    ; CreateNode (4, Text); SetProp (4, TextValue, StringValue url)
    ; InsertChild (1, 2, 0); InsertChild (1, 3, 1); InsertChild (3, 4, 0) ];
  let engine = Text_engine.create ~store:(fun () -> store) ~scale:(fun () -> 1.)
    ~scene:(fun () -> failwith "Text measurement should not paint") in
  let _, layout = Option.get (Text_engine.shaped_flow engine 1 205.) in
  let editor = Lui_text.layout ~line_height:24. layout.lay_base prefix in
  Array.iter (fun (line : Lui_text.line_layout) ->
    check "Wrapped reference titles and their editor share the same baseline within each line"
      (abs_float (line.ll_baseline -. line.ll_top -. editor.lay_lines.(0).ll_baseline) < 0.01))
    layout.lay_lines;
  check "Reusing a title layout avoids rebuilding line geometry during paint"
    (snd (Option.get (Text_engine.shaped_flow engine 1 205.)) == layout);
  check "Changing the available width recomputes wrapped title geometry"
    ((snd (Option.get (Text_engine.shaped_flow engine 1 500.))).lay_width <> layout.lay_width);
  let rects = Lui_text.selection_rects layout (String.length prefix, String.length (prefix ^ url)) in
  check "A wrapped link has a span on each of its lines"
    (match rects with
     | first :: second :: _ -> first.rx > second.rx && first.ry < second.ry
     | _ -> false);
  let flow = Option.get (Text_engine.text_flow engine 1 205.) in
  let label = List.assoc 2 flow.Lui_paint.flow_rects in
  let link = List.assoc 3 flow.flow_rects in
  check "A prefix shares the first baseline of a wrapped link"
    (abs_float (label.y -. link.y) < 0.01 && label.h < link.h);
  let suffix = ": Navigating left in a link pasted into the modal moves the cursor" in
  List.iter (Lui_store.apply_op store)
    [ SetProp (3, StyleClass, StringValue "page-ref")
    ; SetProp (4, TextValue, StringValue "db-test#1601")
    ; CreateNode (5, Text); SetProp (5, TextValue, StringValue suffix)
    ; InsertChild (1, 5, 2) ];
  let flow = Option.get (Text_engine.text_flow engine 1 270.) in
  let link = List.assoc 3 flow.flow_rects and body = List.assoc 5 flow.flow_rects in
  check "Text after an internal link fills the first line before wrapping"
    (abs_float (link.y -. body.y) < 0.01 && body.h > link.h);
  List.iter (Lui_store.apply_op store)
    [ SetExtensionProp (1, "style-class", StringValue "property-value-title")
    ; SetProp (3, StyleClass, StringValue "external-link")
    ; SetProp (4, TextValue, StringValue "https://github.com/logseq/db-test/issues/1599")
    ; SetProp (5, TextValue, StringValue "") ];
  let measure width = (Option.get (Text_engine.text_flow engine 1 width)) in
  let single = measure 1000. in
  check "A snapped property link keeps the measured line count and wraps at narrower widths"
    ((measure (single.flow_width -. 0.5)).flow_height = single.flow_height
     && (measure 180.).flow_height > single.flow_height)

let () =
  let store = Lui_store.create () in
  let tex = "\\frac{X^2}{g_j}" in
  let math = Result.get_ok (Native_katex.layout ~tex ~display:false) in
  let width, height, _ = Native_katex.logical_size math in
  List.iter (Lui_store.apply_op store)
    [ CreateExtension (1, "logseq-span", "")
    ; SetExtensionProp (1, "style-class", StringValue "block-title-wrap")
    ; SetExtensionProp (1, "font-size", FloatValue 16.)
    ; SetExtensionProp (1, "line-height", FloatValue 24.)
    ; CreateNode (2, Text); SetProp (2, TextValue, StringValue "Before ")
    ; CreateNode (3, Image); SetProp (3, WidthValue, IntValue width)
    ; SetProp (3, HeightValue, IntValue height)
    ; SetProp (3, UrlValue, StringValue (Native_katex.resource_url ~tex ~display:false ~dark:false ()))
    ; CreateNode (4, Text); SetProp (4, TextValue, StringValue " after")
    ; InsertChild (1, 2, 0); InsertChild (1, 3, 1); InsertChild (1, 4, 2) ];
  let engine = Text_engine.create ~store:(fun () -> store) ~scale:(fun () -> 1.)
    ~scene:(fun () -> failwith "Text measurement should not paint") in
  let flow = Option.get (Text_engine.text_flow engine 1 300.) in
  let image = List.assoc 3 flow.Lui_paint.flow_rects in
  (* Pango rounds the inline object's ascent to units of 1/1024 px. *)
  let edge_tolerance = 1. /. 1024. in
  check "A read-mode title must contain a tall inline formula"
    (image.Lui_scene.y >= -. edge_tolerance
     && image.y +. image.h <= flow.flow_height +. edge_tolerance)

let () =
  let store = Lui_store.create () in
  List.iter (Lui_store.apply_op store)
    [ CreateExtension (1, "logseq-span", "")
    ; SetExtensionProp (1, "style-class", StringValue "block-title-wrap")
    ; CreateNode (2, Text)
    ; SetProp (2, TextValue, StringValue (String.concat "" (List.init 10 (fun _ -> "words with space "))))
    ; CreateNode (3, Image); SetProp (3, WidthValue, IntValue 22)
    ; SetProp (3, HeightValue, IntValue 19)
    ; SetProp (3, UrlValue, StringValue (Native_katex.resource_url ~tex:"x^2" ~display:false ~dark:false ()))
    ; CreateNode (4, Text); SetProp (4, TextValue, StringValue " z")
    ; InsertChild (1, 2, 0); InsertChild (1, 3, 1); InsertChild (1, 4, 2) ];
  let engine = Text_engine.create ~store:(fun () -> store) ~scale:(fun () -> 1.)
    ~scene:(fun () -> failwith "Text measurement should not paint") in
  let rect = Lui_scene.{ x = 20.; y = 10.; w = 180.; h = 400. } in
  let surface = Option.get (Text_engine.flow_surface engine 1 rect) in
  let lines = surface.surface_layout.lay_lines in
  let last = lines.(Array.length lines - 1) in
  let trailing = surface.surface_x +. last.ll_line.width in
  let last_y = surface.surface_y +. last.ll_top +. last.ll_height /. 2. in
  let first_y = surface.surface_y +. lines.(0).ll_height /. 2. in
  let end_hit x y =
    Text_engine.wrapped_title_end_hit engine 1 rect ~rect_of:(fun _ -> None) ~x ~y in
  check "Only trailing space on the final wrapped title row belongs to the source end"
    (trailing +. 2. < rect.x +. rect.w
     && end_hit (trailing +. 2.) last_y = Some true
     && end_hit (trailing -. 2.) last_y = Some false
     && end_hit (rect.x +. rect.w +. 2.) first_y = Some false)

let () =
  let store = Lui_store.create () in
  List.iter (Lui_store.apply_op store)
    [ CreateExtension (1, "logseq-span", "")
    ; SetExtensionProp (1, "style-class", StringValue "block-title-wrap")
    ; CreateNode (2, Text)
    ; SetProp (2, TextValue, StringValue "Wrapped prose")
    ; CreateExtension (3, "logseq-b", "")
    ; CreateNode (4, Text)
    ; SetProp (4, TextValue, StringValue "Bold")
    ; InsertChild (3, 4, 0); InsertChild (1, 2, 0); InsertChild (1, 3, 1) ];
  let engine = Text_engine.create ~store:(fun () -> store) ~scale:(fun () -> 1.)
    ~scene:(fun () -> failwith "Text measurement should not paint") in
  let rect = Lui_scene.{ x = 20.; y = 10.; w = 180.; h = 72. } in
  let prose = { rect with h = 48. } in
  let bold = { rect with y = 58.; w = 42.; h = 24. } in
  let rect_of = function 2 -> Some prose | 3 | 4 -> Some bold | _ -> None in
  let end_hit x y = Text_engine.wrapped_title_end_hit engine 1 rect ~rect_of ~x ~y in
  check "Blank after a wrapped styled item belongs to the source end only on the last row"
    (end_hit 65. 70. = Some true
     && end_hit 61. 70. = Some false
     && end_hit 203. 46. = Some false);
  let bold_start = String.length "é猫 *Wrapped prose **" in
  Lui_store.apply_op store (SetProp (4, DataAttrs, StringValue
    (Lui_protocol.data_attrs_encode
       [ Render_inline.read_source_start_attr, string_of_int bold_start ])));
  let layout, x0, y0 = Text_engine.text_layout engine 4 bold "Bold" in
  let y = y0 +. layout.lay_lines.(0).ll_height /. 2. in
  check "Single-line text below wrapped prose retains its painted source position"
    (Array.length layout.lay_lines = 1
     && Text_engine.wrapped_title_text_hit engine ~title:1 ~title_rect:rect ~rect_of
          ~node:4 ~rect:bold ~x:x0 ~y = Some bold_start);
  let wrapped = "words with space words with space words with space words" in
  Lui_store.apply_op store (SetProp (4, TextValue, StringValue wrapped));
  let source_start = String.length "é猫 **" in
  Lui_store.apply_op store (SetProp (4, DataAttrs, StringValue
    (Lui_protocol.data_attrs_encode
       [ Render_inline.read_source_start_attr, string_of_int source_start ])));
  let check_final_row ~prefix y =
    let bounds = { rect with y; h = 88. } in
    let title = { rect with h = bounds.y +. bounds.h -. rect.y } in
    let rect_of = function
      | 2 when prefix -> Some { rect with w = 32.; h = 24. }
      | 3 | 4 -> Some bounds
      | _ -> None in
    let layout, x0, y0 = Text_engine.text_layout engine 4 bounds wrapped in
    let lines = layout.lay_lines in
    check "The test fixture needs at least two bold lines" (Array.length lines > 1);
    let last = lines.(Array.length lines - 1) in
    let edge = x0 +. last.ll_line.width in
    check "The test fixture needs blank space inside the bold item bounds"
      (edge +. 2. < bounds.x +. bounds.w);
    let final_y = y0 +. last.ll_top +. last.ll_height /. 2. in
    let earlier_y = y0 +. lines.(0).ll_height /. 2. in
    let hit x y = Text_engine.wrapped_title_end_hit engine 1 title ~rect_of ~x ~y in
    hit (edge +. 2.) final_y = Some true
    && hit (edge -. 2.) final_y = Some false
    && hit (bounds.x +. bounds.w -. 2.) earlier_y = Some false
  in
  let after_prose = check_final_row ~prefix:true 34. in
  let bold_rect = { rect with y = 34.; h = 88. } in
  let title_rect = { rect with h = 112. } in
  let layout, x0, y0 = Text_engine.text_layout engine 4 bold_rect wrapped in
  let line = layout.lay_lines.(0) in
  let units = line.ll_units in
  let row_end = units.(Array.length units - 1).ce in
  let y = y0 +. line.ll_height /. 2. in
  let hit x = Text_engine.wrapped_title_text_hit engine ~title:1 ~title_rect ~rect_of
      ~node:4 ~rect:bold_rect ~x ~y in
  check "Wrapped title hits retain the painted row's byte offsets after the prefix"
    (hit x0 = Some source_start
     && hit (bold_rect.x +. bold_rect.w -. 1.) = Some (source_start + row_end));
  Lui_store.apply_op store (RemoveChild (1, 2));
  let all_bold = check_final_row ~prefix:false 10. in
  check (Printf.sprintf "Wrapped bold final row: after prose=%b all bold=%b" after_prose all_bold)
    (after_prose && all_bold)

let () =
  let store = Lui_store.create () in
  let backend =
    { backend_profile = profile MacOS GenericHost
    ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) }
  in
  let registry = Lui_extension.registry () in
  Logseq_el.register_all registry;
  Logseq_katex.register registry;
  Logseq_codemirror.register registry;
  Logseq_editor.register registry;
  let prefix = "é猫 **before `" in
  let app = Lui_app.create_with_extensions backend registry () (fun () () -> ())
    (fun _ _ _ ->
      Lui_elements.row (Render_inline.parse ~source_offsets:true ~display_math_row:`Text_width
        (prefix ^ "code`**"))) in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
    ignore (Lui_app.start app);
    ignore (Lui_app.flush app);
    check "Native inline code retains its first content byte within enclosing markup"
      (List.exists (fun id ->
         Lui_store.string_prop store id "text" = Some "code"
         && Lui_query.data_attr store id Render_inline.read_source_start_attr
            = Some (string_of_int (String.length prefix))) (Lui_store.preorder store)))

let with_read_title ?query_function source f =
  let store = Lui_store.create () in
  let backend =
    { backend_profile = profile MacOS GenericHost
    ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) }
  in
  let registry = Lui_extension.registry () in
  Logseq_el.register_all registry;
  Logseq_katex.register registry;
  Logseq_codemirror.register registry;
  Logseq_editor.register registry;
  let previous_model_source = !Runtime.model_source in
  let app = Lui_app.create_with_extensions backend registry Model.initial
    (fun model () -> model)
    (fun _ models _ ->
      Runtime.model_source := Some models;
      Render.wrap ~source_offsets:true ?query_function source) in
  Fun.protect ~finally:(fun () ->
    ignore (Lui_app.dispose app);
    Runtime.model_source := previous_model_source) (fun () ->
    ignore (Lui_app.start app);
    ignore (Lui_app.flush app);
    let title = List.find (Text_engine.is_title_flow store) (Lui_store.preorder store) in
    let column = List.hd (Lui_store.child_ids store title) in
    let engine = Text_engine.create ~store:(fun () -> store) ~scale:(fun () -> 1.)
      ~scene:(fun () -> failwith "Text hit testing should not paint") in
    f store engine title (Lui_store.child_ids store column))

let check_explicit_title_rows () =
  let prefix = "é猫 FIRST [^note]" in
  let first = prefix ^ " ROWONE" in
  let source = first ^ "\nSECOND [^note] FINALLONGSUFFIX" in
  with_read_title source (fun store engine title rows ->
    let first_row, last_row =
      match rows with
      | [first; last] -> first, last
      | _ -> failwith "Expected two independently rendered title rows"
    in
    let bounds x y w h = Lui_scene.{ x; y; w; h } in
    let title_rect = bounds 20. 10. 260. 48. in
    let row_geometry row y suffix_width =
      (row, bounds 20. y 260. 24.)
      :: List.combine (Lui_store.child_ids store row)
           [bounds 20. y 75. 24.; bounds 95. y 35. 24.; bounds 130. y suffix_width 24.]
    in
    let geometry = row_geometry first_row 10. 78. @ row_geometry last_row 34. 150. in
    let rect_of id = List.assoc_opt id geometry in
    let suffix = List.find
      (fun id -> Lui_store.string_prop store id "text" = Some " ROWONE")
      (Lui_store.child_ids store first_row) in
    let hit node rect x y =
      Text_engine.wrapped_title_text_hit engine ~title ~title_rect ~rect_of ~node ~rect ~x ~y in
    check "Explicit title lines preserve source offsets after footnotes and in trailing space"
      (hit suffix (Option.get (rect_of suffix)) 130. 22. = Some (String.length prefix)
       && hit first_row (Option.get (rect_of first_row)) 230. 22. = Some (String.length first)
       && hit title title_rect 300. 46. = Some (String.length source)))

let check_explicit_rtl_title_row () =
  let prefix = "é猫 FIRST " ^ String.concat "" (List.init 11 (fun _ -> "[^note] "))
               ^ "ROWONE\nHEBREW [^note]" in
  let rtl_text = " שלום עולם שלום עולם שלום עולם שלום עולם" in
  let source = prefix ^ rtl_text ^ "\nASCII TAIL" in
  with_read_title source (fun store engine title rows ->
    let row = match rows with
      | [_; rtl; _] -> rtl
      | _ -> failwith "Expected three independently rendered title rows" in
    let children = Lui_store.child_ids store row in
    let suffix = List.find
      (fun id -> Lui_store.string_prop store id "text" = Some rtl_text) children in
    let title_rect = Lui_scene.{ x = 20.; y = 10.; w = 420.; h = 218. } in
    let row_rect = { title_rect with y = 34.; h = 170. } in
    let suffix_rect = { row_rect with x = 130.; w = 78. } in
    let geometry = (row, row_rect) :: List.combine children
      [{ row_rect with w = 75.; h = 24. };
       { row_rect with x = 95.; w = 35.; h = 24. };
       suffix_rect] in
    let rect_of id = List.assoc_opt id geometry in
    let layout, left, top = Text_engine.text_layout engine suffix suffix_rect rtl_text in
    let lines = layout.lay_lines in
    check "The explicit-row RTL fixture wraps" (Array.length lines > 1);
    let last = lines.(Array.length lines - 1) in
    check "The explicit row ends with right-to-left text"
      (last.ll_units.(Array.length last.ll_units - 1).crtl);
    let x = left +. last.ll_line.width +. 2. in
    let y = top +. last.ll_top +. last.ll_height /. 2. in
    let local = Lui_text.hit_test layout (x -. left, y -. top) in
    check "The shaped editor hit lands before the logical end of the RTL run"
      (local < String.length rtl_text);
    check "Blank space beside an explicit RTL row retains its painted source byte"
      (Text_engine.wrapped_title_text_hit engine ~title ~title_rect ~rect_of
         ~node:row ~rect:row_rect ~x ~y = Some (String.length prefix + local)))

let check_explicit_title_text_box_hit () =
  let prefix = "é猫 FIRST [^note] ROWONE\nBEFORE <br>" in
  with_read_title (prefix ^ " AFTERLONG\nFINALTAIL") (fun store engine title rows ->
    let row = List.nth rows 1 in
    let leaf = List.find
      (fun id -> Lui_store.string_prop store id "text" = Some " AFTERLONG")
      (Lui_store.child_ids store row) in
    let title_rect = Lui_scene.{ x = 20.; y = 10.; w = 400.; h = 96. } in
    let row_rect = { title_rect with y = 34.; h = 48. } in
    let rect = { row_rect with x = 96.; w = 100. } in
    let rect_of id =
      if id = row then Some row_rect else if id = leaf then Some rect else None in
    let hit y =
      Text_engine.wrapped_title_text_hit engine ~title ~title_rect ~rect_of
        ~node:leaf ~rect ~x:97. ~y in
    check "Vertical space inside explicit title text keeps the glyph's source byte"
      (hit 58. = Some (String.length prefix) && hit 35. = hit 58.))

let check_inline_html_title_hit () =
  let prefix = "é猫 FIRST [^note] ROWONE\nBEFORE <kbd>" in
  with_read_title (prefix ^ "KBDWORD</kbd> END") (fun store engine title rows ->
    let row = List.nth rows 1 in
    let leaf = List.find
      (fun id -> Lui_store.string_prop store id "text" = Some "KBDWORD")
      (Lui_store.preorder store) in
    let title_rect = Lui_scene.{ x = 20.; y = 10.; w = 400.; h = 48. } in
    let row_rect = { title_rect with y = 34.; h = 24. } in
    let rect = { row_rect with x = 96.; w = 100. } in
    let rect_of id =
      if id = row then Some row_rect else if id = leaf then Some rect else None in
    check "A click in inline HTML retains the painted text's source byte"
      (Text_engine.wrapped_title_text_hit engine ~title ~title_rect ~rect_of
         ~node:leaf ~rect ~x:97. ~y:46. = Some (String.length prefix)))

let check_inline_timestamp_title_hit () =
  let prefix = "é猫 FIRST [^note] ROWONE\nBEFORE " in
  let timestamp = "<2026-09-27 Sun>" in
  with_read_title (prefix ^ timestamp ^ " END") (fun store engine title rows ->
    let row = List.nth rows 1 in
    let leaf = List.find
      (fun id -> Lui_store.string_prop store id "text" = Some timestamp)
      (Lui_store.child_ids store row) in
    let title_rect = Lui_scene.{ x = 20.; y = 10.; w = 400.; h = 48. } in
    let row_rect = { title_rect with y = 34.; h = 24. } in
    let rect = { row_rect with x = 96.; w = 160. } in
    let rect_of id =
      if id = row then Some row_rect else if id = leaf then Some rect else None in
    check "A click on a timestamp retains the painted source position"
      (Text_engine.wrapped_title_text_hit engine ~title ~title_rect ~rect_of
         ~node:leaf ~rect ~x:97. ~y:46. = Some (String.length prefix)))

let check_function_macro_title_hit () =
  let prefix = "é猫 FIRST [^note] ROWONE\nBEFORE " in
  let expression = "UNRESOLVED" in
  let literal = "{{function " ^ expression ^ "}}" in
  let query_function context expression =
    let result = if expression = "RESOLVED" then
        Wire.Map [Wire.String expression, Wire.String "computed result"]
      else Wire.Nil in
    Signal.constant context.Lui_ui.ui_scheduler result in
  let source = prefix ^ literal ^ " {{function RESOLVED}} END" in
  with_read_title ~query_function source (fun store engine title rows ->
    let row = List.nth rows 1 in
    let leaf value = List.find
      (fun id -> Lui_store.string_prop store id "text" = Some value)
      (Lui_store.child_ids store row) in
    let title_rect = Lui_scene.{ x = 20.; y = 10.; w = 400.; h = 48. } in
    let row_rect = { title_rect with y = 34.; h = 24. } in
    let hit node =
      let rect = { row_rect with x = 96.; w = 200. } in
      let rect_of id =
        if id = row then Some row_rect else if id = node then Some rect else None in
      Text_engine.wrapped_title_text_hit engine ~title ~title_rect ~rect_of
        ~node ~rect ~x:97. ~y:46. in
    check "A click on a literal function macro retains its source position"
      (hit (leaf literal) = Some (String.length prefix)
       && hit (leaf "computed result") = None))

let check_unknown_macro_title_hit () =
  let prefix = "é猫 FIRST [^note] ROWONE\nBEFORE " in
  let literal = "{{auditunknown UNRESOLVED}}" in
  let normalized_prefix = prefix ^ literal ^ " END\nBEFORE " in
  let spaced_prefix = normalized_prefix ^ "{{auditunknown  UNRESOLVED}} END\nBEFORE " in
  let source = spaced_prefix ^ "{{auditunknown  X,Y,Z}} END" in
  with_read_title source (fun store engine title rows ->
    let title_rect = Lui_scene.{ x = 20.; y = 10.; w = 400.; h = 96. } in
    let shown_offset = String.length "{{auditunknown UNRESO" in
    let hit row y shown shown_offset =
      let rec warning id =
        if Lui_store.string_prop store id "text" = Some shown then Some id
        else List.find_map warning (Lui_store.child_ids store id) in
      let leaf = Option.get (warning row) in
      let row_rect = { title_rect with y; h = 24. } in
      let rect = { row_rect with x = 96.; w = 280. } in
      let rect_of id =
        if id = row then Some row_rect else if id = leaf then Some rect else None in
      let layout = Text_engine.input_layout engine leaf rect shown in
      let caret = Text_engine.input_caret engine layout shown_offset in
      Text_engine.wrapped_title_text_hit engine ~title ~title_rect ~rect_of
        ~node:leaf ~rect ~x:caret.x ~y:(caret.y +. caret.h /. 2.) in
    check "A click on a verbatim unknown macro retains its source position"
      (hit (List.nth rows 1) 34. literal shown_offset =
       Some (String.length prefix + shown_offset));
    check "A click beyond collapsed macro whitespace includes the hidden byte"
      (hit (List.nth rows 2) 58. literal shown_offset =
       Some (String.length normalized_prefix + shown_offset + 1));
    let spaced = "{{auditunknown X, Y, Z}}" in
    let spaced_hit text = hit (List.nth rows 3) 82. spaced (String.length text) in
    let before_y = Some (String.length (spaced_prefix ^ "{{auditunknown  X,")) in
    check "Clicks at and beyond generated separator spaces retain their source positions"
      (spaced_hit "{{auditunknown X," = before_y
       && spaced_hit "{{auditunknown X, " = before_y
       && spaced_hit "{{auditunknown X, Y, Z" =
          Some (String.length (spaced_prefix ^ "{{auditunknown  X,Y,Z"))))

let check_display_math_prose_hits () =
  let first = "é猫 FIRST " ^ String.concat "" (List.init 11 (fun _ -> "[^note] ")) ^ "ROWONE" in
  let before_math = first ^ "\nBEFORE " in
  let math = before_math ^ "$$x^2+1$$" in
  let after_math = math ^ " AFTERLONG" in
  let source = after_math ^ "\nFINALTAIL" in
  with_read_title source (fun store engine title rows ->
    let first_row, before_row, after_row, last_row =
      match rows with
      | [first; before; _formula; after; last] -> first, before, after, last
      | _ -> failwith "Expected a centered formula between separate prose rows"
    in
    let bounds x y w h = Lui_scene.{ x; y; w; h } in
    let row_geometry row y =
      let _, children = List.fold_left (fun (x, acc) child ->
        let w = match Lui_store.string_prop store child "text" with
          | Some " " -> 4.
          | Some _ -> 110.
          | None -> 34. in
        x +. w, (child, bounds x y w 24.) :: acc)
        (20., []) (Lui_store.child_ids store row) in
      (row, bounds 20. y 700. 24.) :: children
    in
    let after_leaf = List.hd (Lui_store.child_ids store after_row) in
    let geometry =
      row_geometry first_row 10. @ row_geometry before_row 34.
      @ row_geometry after_row 114. @ row_geometry last_row 138. in
    let rect_of id = List.assoc_opt id geometry in
    let title_rect = bounds 20. 10. 700. 152. in
    List.iter (fun (node, x, y, expected) ->
      let actual = Text_engine.wrapped_title_text_hit engine ~title ~title_rect ~rect_of
        ~node ~rect:(Option.get (rect_of node)) ~x ~y in
      check (Printf.sprintf "A display-math prose hit retains source byte %d" expected)
        (actual = Some expected))
      [ after_leaf, 20., 126., String.length math
      ; first_row, 690., 22., String.length first
      ; before_row, 690., 46., String.length before_math
      ; after_row, 690., 126., String.length after_math ])

let check_named_emoji_title_hit () =
  let prefix = "é猫 FIRST [^note] ROWONE\nBEFORE " in
  let token = ":smile:" in
  let glyph = "😄" in
  let start = String.length prefix in
  with_read_title (prefix ^ token ^ " END") (fun store engine title rows ->
    let row = List.nth rows 1 in
    let leaf = List.find (fun id -> Lui_store.string_prop store id "text" = Some glyph)
      (Lui_store.child_ids store row) in
    let title_rect = Lui_scene.{ x = 20.; y = 10.; w = 400.; h = 48. } in
    let row_rect = { title_rect with y = 34.; h = 24. } in
    let rect = { row_rect with x = 96.; w = 80. } in
    let rect_of id =
      if id = row then Some row_rect else if id = leaf then Some rect else None in
    let layout = Text_engine.input_layout engine leaf rect glyph in
    let hit offset =
      let caret = Text_engine.input_caret engine layout offset in
      Text_engine.wrapped_title_text_hit engine ~title ~title_rect ~rect_of
        ~node:leaf ~rect ~x:caret.x ~y:(caret.y +. caret.h /. 2.) in
    check "Named emoji glyph edges retain both source token boundaries"
      (hit 0 = Some start && hit (String.length glyph) = Some (start + String.length token)))

let check_hiccup_title_hit () =
  let prefix = "é猫 FIRST [^note] ROWONE\nBEFORE " in
  let start = String.length prefix in
  let check_edges ?(blank_before = "") ?(blank_after = "") first_line suffix =
    let text = blank_before ^ first_line ^ suffix ^ blank_after in
    let escaped = String.concat "\\n" (String.split_on_char '\n' text) in
    let token = Printf.sprintf {|[:span "%s"]|} escaped in
    with_read_title (prefix ^ token ^ " END") (fun store engine title rows ->
      let row = List.nth rows 1 in
      let leaf = List.find (fun id -> Lui_store.string_prop store id "text" = Some text)
        (Lui_store.preorder store) in
      let parent = Option.get (Lui_store.parent store leaf) in
      let title_rect = Lui_scene.{ x = 20.; y = 10.; w = 460.; h = 144. } in
      let row_rect = { title_rect with y = 34.; h = 96. } in
      let width, _ = Text_engine.measure_text engine leaf first_line in
      let rect = { row_rect with x = 96.; w = width +. 1. } in
      let rect_of id =
        if id = row then Some row_rect
        else if id = leaf || id = parent then Some rect
        else None in
      let layout, left, top = Text_engine.text_layout engine leaf rect text in
      let lines = Array.to_list layout.lay_lines
        |> List.filter (fun (line : Lui_text.line_layout) ->
          let shaped = line.ll_line in
          String.exists (function 'A' .. 'Z' -> true | _ -> false)
            (String.sub layout.lay_text shaped.start (shaped.stop - shaped.start)))
        |> Array.of_list in
      let last = lines.(Array.length lines - 1) in
      check "Wrapped Hiccup ends to the left of the element midpoint"
        (suffix = "" || (Array.length lines = 2 && last.ll_line.width < rect.w /. 2.));
      let hit (line : Lui_text.line_layout) x =
        let y = top +. line.ll_top +. line.ll_height /. 2. in
        Text_engine.wrapped_title_text_hit engine ~title ~title_rect ~rect_of
          ~node:leaf ~rect ~x ~y in
      check (Printf.sprintf "Rendered Hiccup %S retains both visible edge boundaries" text)
        (hit lines.(0) (left +. 0.5) = Some start
         && hit last (left +. last.ll_line.width -. 0.5)
            = Some (start + String.length token))) in
  check_edges "HICCUP" "";
  check_edges "HICCUP HICCUP HICCUP" " Z";
  check_edges ~blank_after:"\n\n" "VISIBLE" "";
  check_edges ~blank_before:"\n\n" "VISIBLE" "";
  check_edges ~blank_after:"\n\u{00a0}\n\u{00a0}" "VISIBLE" "";
  check_edges ~blank_before:"\u{00a0}\n\u{00a0}\n" "VISIBLE" "";
  let first_line = "HICCUP HICCUP HICCUP" in
  let first = first_line ^ " ENDLEFT" and second = first_line ^ " STARTRIGHT" in
  let token = Printf.sprintf {|[:span "%s" "%s"]|} first second in
  with_read_title (prefix ^ token ^ " END") (fun store engine title rows ->
    let row = List.nth rows 1 in
    let leaf text =
      List.find (fun id -> Lui_store.string_prop store id "text" = Some text)
        (Lui_store.preorder store) in
    let left = leaf first and right = leaf second in
    let parent = Option.get (Lui_store.parent store left) in
    let width, _ = Text_engine.measure_text engine left first_line in
    let box = Lui_scene.{ x = 96.; y = 34.; w = width +. 1.; h = 0. } in
    let shape id rect text =
      let layout, _, _ = Text_engine.text_layout engine id rect text in
      check "Each Hiccup child wraps into two painted rows"
        (Array.length layout.lay_lines = 2);
      { rect with Lui_scene.h = layout.lay_height } in
    let left_box = shape left box first in
    let right_box = shape right { box with y = box.y +. left_box.h } second in
    let atomic_box = { box with h = left_box.h +. right_box.h } in
    let row_rect = { atomic_box with x = 20.; w = 460. } in
    let title_rect = { row_rect with y = 10.; h = row_rect.h +. 48. } in
    let rect_of id =
      if id = row then Some row_rect
      else if id = parent then Some atomic_box
      else if id = left then Some left_box
      else if id = right then Some right_box
      else None in
    let hit node rect text ~last =
      let layout, x, y = Text_engine.text_layout engine node rect text in
      let line = layout.lay_lines.(if last then 1 else 0) in
      let x = x +. (if last then line.ll_line.width -. 0.5 else 0.5) in
      let y = y +. line.ll_top +. line.ll_height /. 2. in
      Text_engine.wrapped_title_text_hit engine ~title ~title_rect ~rect_of ~node ~rect ~x ~y in
    check "Adjacent wrapped children choose boundaries of the complete Hiccup"
      (hit left left_box first ~last:true = Some start
       && hit right right_box second ~last:false = Some (start + String.length token)));
  let token = {|[:span [:img {:src "https://example.org/audit.png" :width 550 :height 120}] "CAPTION"]|} in
  with_read_title (prefix ^ token ^ " END") (fun store engine title rows ->
    let row = List.nth rows 1 in
    let nodes = Lui_store.preorder store in
    let image = List.find (fun id -> Lui_store.kind store id = "image") nodes in
    let caption = List.find (fun id -> Lui_store.string_prop store id "text" = Some "CAPTION") nodes in
    let parent = Option.get (Lui_store.parent store caption) in
    let image_rect = Lui_scene.{ x = 96.; y = 34.; w = 550.; h = 120. } in
    let caption_rect = { image_rect with y = image_rect.y +. image_rect.h; w = 80.; h = 24. } in
    let row_rect = { image_rect with x = 20.; w = 640.; h = 144. } in
    let title_rect = { row_rect with y = 10.; h = 168. } in
    let geometry =
      [ row, row_rect; parent, { image_rect with h = row_rect.h };
        image, image_rect; caption, caption_rect ] in
    let rect_of id = List.assoc_opt id geometry in
    let hit node rect x y =
      Text_engine.wrapped_title_text_hit engine ~title ~title_rect ~rect_of ~node ~rect ~x ~y
    in
    let stop = Some (start + String.length token) in
    check "The leading caption glyph keeps the trailing boundary of the image above it"
      (hit image image_rect 570. 92. = stop && hit caption caption_rect 98. 166. = stop));
  let caption_text = "CAPTION CAPTION CAPTION CAPTION" in
  let token = Printf.sprintf
    {|[:span [:img {:src "https://example.org/audit.png" :width 30 :height 72}] "%s"]|}
    caption_text in
  with_read_title (prefix ^ token ^ " END") (fun store engine title rows ->
    let row = List.nth rows 1 in
    let nodes = Lui_store.preorder store in
    let image = List.find (fun id -> Lui_store.kind store id = "image") nodes in
    let caption = List.find (fun id -> Lui_store.string_prop store id "text" = Some caption_text) nodes in
    let parent = Option.get (Lui_store.parent store caption) in
    let image_rect = Lui_scene.{ x = 96.; y = 34.; w = 30.; h = 72. } in
    let caption_rect = { image_rect with x = 130.; w = 80.; h = 80. } in
    let row_rect = { image_rect with x = 20.; w = 640.; h = 104. } in
    let title_rect = { row_rect with y = 10.; h = 128. } in
    let atomic_rect = { image_rect with w = 200.; h = 80. } in
    let geometry =
      [ row, row_rect; parent, atomic_rect; image, image_rect; caption, caption_rect ] in
    let rect_of id = List.assoc_opt id geometry in
    let layout, _, top = Text_engine.text_layout engine caption caption_rect caption_text in
    check "The tall-image caption wraps into four painted rows"
      (Array.length layout.lay_lines = 4);
    let last = layout.lay_lines.(Array.length layout.lay_lines - 1) in
    let y = top +. last.ll_top +. last.ll_height /. 2. in
    let hit =
      Text_engine.wrapped_title_text_hit engine ~title ~title_rect ~rect_of
        ~node:caption ~rect:caption_rect ~x:140. ~y in
    let stop = Some (start + String.length token) in
    check "A late caption line beside a tall image keeps the trailing source boundary"
      (hit = stop);
    let seam_image_rect = { image_rect with w = 150. } in
    let seam_caption_rect = { caption_rect with x = 250. } in
    let seam_atomic_rect = { atomic_rect with w = 240. } in
    let seam_geometry =
      [ row, row_rect; parent, seam_atomic_rect; image, seam_image_rect; caption, seam_caption_rect ] in
    let seam_rect_of id = List.assoc_opt id seam_geometry in
    let first = layout.lay_lines.(0) in
    let upper_y = top +. first.ll_top +. first.ll_height /. 2. in
    let hit_seam node rect x =
      Text_engine.wrapped_title_text_hit engine ~title ~title_rect ~rect_of:seam_rect_of
        ~node ~rect ~x ~y:upper_y in
    check "Moving right across an upper image-caption seam preserves the trailing source boundary"
      (hit_seam image seam_image_rect 242. = stop
       && hit_seam caption seam_caption_rect 254. = stop));
  let image width height = Printf.sprintf
    {|[:img {:src "https://example.org/audit.png" :width %d :height %d}]|} width height in
  let token = Printf.sprintf "[:span %s %s]" (image 320 120) (image 160 24) in
  with_read_title (prefix ^ token ^ " END") (fun store engine title rows ->
    let row = List.nth rows 1 in
    let left, right =
      match List.filter (fun id -> Lui_store.kind store id = "image") (Lui_store.preorder store) with
      | [left; right] -> left, right
      | _ -> failwith "Expected two Hiccup images" in
    let parent = Option.get (Lui_store.parent store left) in
    let left_rect = Lui_scene.{ x = 96.; y = 34.; w = 320.; h = 120. } in
    let seam = left_rect.x +. left_rect.w in
    let right_rect = { left_rect with x = seam; w = 160.; h = 24. } in
    let row_rect = { left_rect with x = 20.; w = 640. } in
    let title_rect = { row_rect with y = 10.; h = 144. } in
    let geometry =
      [ row, row_rect; parent, { left_rect with w = 480. };
        left, left_rect; right, right_rect ] in
    let rect_of id = List.assoc_opt id geometry in
    let hit node rect x =
      Text_engine.wrapped_title_text_hit engine ~title ~title_rect ~rect_of ~node ~rect ~x ~y:46.
    in
    let stop = Some (start + String.length token) in
    check "Moving right across same-row images preserves the trailing source boundary"
      (hit left left_rect (seam -. 4.) = stop && hit right right_rect (seam +. 4.) = stop))

let () =
  if Host_platform.is_macos then begin
    let uses_webview = Asset_dom.video_uses_webview in
    List.iter (fun (url, expected) ->
      check ("macOS WebM playback route for " ^ url) (uses_webview url = expected))
      [ "file:///media/caf%C3%A9%20%23.WEBM", true
      ; "file://localhost/media/clip.webm", true
      ; "file://remote.example/media/clip.webm", false
      ; "file:///media/clip.mp4", false ]
  end

let () =
  if Host_platform.is_macos then
    check "HTTPS audio without an asset hint must use WebKit"
      (Asset_dom.audio_uses_webview ~http_webm_audio:false "https://example.test/embedded.mp3")

let () =
  let cases =
    [ "2", Some 2; " 03 ", Some 3; "4", Some 3;
      "999999999999999999999999", Some 3; "0", None; "-1", None;
      "", None; "1.5", None; "0x2", None ]
  in
  List.iter (fun (input, expected) ->
    check (Printf.sprintf "Native PDF page entry %S" input)
      (Pdf.page_entry ~page_count:3 input = expected))
    cases

let () =
  let module Pdf = Host_pdf_viewer in
  let store = Lui_store.create () in
  let id = 1 in
  Lui_store.apply_op store (CreateExtension (id, "logseq-pdf", ""));
  Lui_store.apply_op store
    (SetExtensionProp (id, "attrs",
       StringValue {|{"path":"mixed-width-fixture.pdf","instance":"pager-test","page":"1"}|}));
  let attrs = Option.get (Pdf.attrs_of store id) in
  let state = Pdf.state_for id attrs in
  let rect = Lui_scene.rect in
  let viewport = rect 0. 0. 640. 800. in
  let page_at_scroll offset =
    Pdf.report_viewport_page id state attrs viewport
      [ 1, rect 200. (-.offset) 240. 800.
      ; 2, rect 12. (812. -. offset) 2400. 800. ];
    Pdf.current_page state attrs
  in
  let before = page_at_scroll 520. in
  let after = page_at_scroll 760. in
  Hashtbl.remove Pdf.states id;
  check "Native PDF scrolling advances when the next page has the greater visible area fraction"
    (before = 1 && after = 2)

let () =
  let module Pdf = Host_pdf_viewer in
  let store = Lui_store.create () in
  let id = 1 in
  Lui_store.apply_op store (CreateExtension (id, "logseq-pdf", ""));
  Lui_store.apply_op store
    (SetExtensionProp (id, "attrs",
       StringValue {|{"path":"blocked-pan-fixture.pdf","instance":"pan-test","page":"1","scale":"page-actual"}|}));
  let attrs = Option.get (Pdf.attrs_of store id) in
  let state = { (Pdf.state_for id attrs) with page_count = 2 } in
  Hashtbl.replace Pdf.states id state;
  Hashtbl.replace state.page_sizes 1 (2400., 320.);
  Hashtbl.replace state.page_sizes 2 (240., 360.);
  let frame = Lui_scene.rect 0. 0. 640. 640. in
  let input = Pdf.handle_input store ~scale:1.
    ~rect_of:(fun _ -> frame) ~hit_path:(fun ~x:_ ~y:_ -> [id]) in
  let pointer = !Pdf.last_pointer in
  ignore (input (Lui_window.Input.Move (100., 200.)));
  let blocked = input (Lui_window.Input.Wheel (-100., 0.)) && Pdf.current_page state attrs = 1 in
  let moved = input (Lui_window.Input.Wheel (100., 0.)) && Pdf.current_page state attrs = 2 in
  Pdf.last_pointer := pointer;
  Hashtbl.remove Pdf.states id;
  check "Blocked PDF pans preserve the selected page; moving pans can update it" (blocked && moved)

(* Keep the fit calculation independent of the PDF backend installed on CI. *)
let () =
  let module Pdf = Host_pdf_viewer in
  let store = Lui_store.create () in
  let id = 1 in
  Lui_store.apply_op store (CreateNode (id, Column));
  Lui_store.apply_op store
    (SetExtensionProp (id, "attrs",
       StringValue {|{"path":"auto-fit-fixture.pdf","page":"2","scale":"auto"}|}));
  let attrs = Option.get (Pdf.attrs_of store id) in
  let state = Pdf.state_for id attrs in
  Hashtbl.replace state.page_sizes 1 (420., 600.);
  Hashtbl.replace state.page_sizes 2 (1200., 600.);
  let frame = Lui_scene.rect 0. 0. 640. 700. in
  let geom = Pdf.geometry (Pdf.pdf_context 1. frame) attrs frame in
  let wide_page = Pdf.unscrolled_page state attrs geom 2 in
  Hashtbl.remove Pdf.states id;
  check "Auto Fit keeps a landscape page after a narrower cover within the PDF viewport"
    (wide_page.w <= frame.w -. 2. *. geom.page_margin)

let () =
  (* None, Sub, Up, Average and Paeth applied to five xref rows. *)
  let encoded_rows = String.concat "" [
    "\x00\x01\x00\xfa\x00";
    "\x01\x01\x00\x02\xfd";
    "\x02\x00\x00\x02\x00";
    "\x03\x01\x01\x04\xfd";
    "\x04\x00\x01\x02\x00";
  ] in
  let data = Host_png.deflate_stored (Bytes.of_string encoded_rows) in
  let stream = Printf.sprintf
    "11 0 obj\n<< /Type /XRef /Size 12 /Index [1 2 8 3] /W [1 2 1] \
     /Filter /FlateDecode /DecodeParms << /Predictor 15 /Columns 4 >> \
     /Length %d >>\nstream\n%s\nendstream\nendobj\n"
    (String.length data) data in
  let offsets, _ = Host_pdf_viewer.parse_xref_stream stream in
  check "PNG prediction preserves all object offsets across xref subsections"
    (Hashtbl.length offsets = 5
     && List.for_all (fun (object_number, offset) ->
       Hashtbl.find_opt offsets object_number = Some offset)
       [ 1, 250; 2, 259; 8, 261; 9, 519; 10, 777 ])

let () =
  let data = Host_png.deflate_stored (Bytes.of_string "\x01\x00\xfa\x00") in
  let stream = Printf.sprintf
    "2 0 obj\n<< /Type /XRef /Size 3 /Index [1 1] /W [1 2 1] \
     /Filter /FlateDecode /DecodeParms << /Predictor null >> \
     /Length %d >>\nstream\n%s\nendstream\nendobj\n"
    (String.length data) data in
  let offsets, _ = Host_pdf_viewer.parse_xref_stream stream in
  check "A null predictor defaults to plain FlateDecode"
    (Hashtbl.find_opt offsets 1 = Some 250)

let () =
  let path = Filename.temp_file "pdf-structure" ".pdf" in
  Fun.protect ~finally:(fun () -> Sys.remove path) (fun () ->
    let false_row = Some (`Bool false) in
    let cases =
      [ "", false_row, false_row, false_row
      ; "/AcroForm null /Collection 2 0 R", false_row, false_row, false_row
      ; "/AcroForm << /XFA 2 0 R /SigFlags null >>", Some (`Bool true), false_row, false_row
      ; "/AcroForm 4 0 R /Collection 4 0 R", None, None, None ]
    in
    List.iter (fun (catalog_entries, acroform, xfa, collection) ->
      let header = "%PDF-1.7\n" in
      let catalog = Printf.sprintf "1 0 obj\n<< /Type /Catalog %s >>\nendobj\n" catalog_entries in
      let null_object = "2 0 obj\nnull\nendobj\n" in
      let markers = "/AcroForm /XFA /Collection /SigFlags /Encrypt" in
      let decoy = Printf.sprintf "3 0 obj\n<< /Length %d >>\nstream\n%s\nendstream\nendobj\n"
        (String.length markers) markers in
      let objects = header ^ catalog ^ null_object ^ decoy in
      let xref = Printf.sprintf
        "xref\n0 4\n0000000000 65535 f \n%010d 00000 n \n%010d 00000 n \n%010d 00000 n \n\
         trailer\n<< /Size 4 /Root 1 0 R /Encrypt null >>\nstartxref\n%d\n%%%%EOF\n"
        (String.length header) (String.length (header ^ catalog))
        (String.length (header ^ catalog ^ null_object)) (String.length objects) in
      Out_channel.with_open_bin path (fun out -> Out_channel.output_string out (objects ^ xref));
      let rows = Host_pdf_viewer.metadata_structure_rows path in
      List.iter (fun (key, expected) ->
        check (Printf.sprintf "PDF metadata %s for catalog %S" key catalog_entries)
          (List.assoc_opt key rows = expected))
        [ "IsAcroFormPresent", acroform; "IsXFAPresent", xfa
        ; "IsCollectionPresent", collection
        ; "IsSignaturesPresent", Option.map (fun _ -> `Bool false) acroform
        ; "EncryptFilterName", Some `Null ])
      cases)

let () =
  let module Pdf = Host_pdf_viewer in
  let store = Lui_store.create () in
  let path = "shared-raster-fixture.pdf" in
  let mount id =
    Lui_store.apply_op store (CreateExtension (id, "logseq-pdf", ""));
    Lui_store.apply_op store
      (SetExtensionProp (id, "attrs",
         StringValue (Printf.sprintf {|{"path":%S}|} path)));
    Pdf.state_for id (Option.get (Pdf.attrs_of store id))
  in
  let left = mount 1 and right = mount 2 in
  let left_search = Atomic.make false and right_search = Atomic.make false in
  left.search_job <- Some left_search;
  right.search_job <- Some right_search;
  let image = Lui_scene.new_image ~w:2 ~h:2 (Bytes.make 16 '\255') in
  let key = path, 1, 1000, false in
  Hashtbl.add Pdf.image_cache key { image; used_at = 1 };
  Pdf.image_cache_bytes := 16;
  Lui_store.apply_op store (DropNode 1);
  Pdf.release_unmounted store;
  check "Closing a PDF viewer cancels only its search and keeps shared pages"
    (Atomic.get left_search && not (Atomic.get right_search)
     && not (Hashtbl.mem Pdf.states 1) && Hashtbl.mem Pdf.image_cache key
     && !(Pdf.image_cache_bytes) = 16);
  Lui_store.apply_op store (DropNode 2);
  Pdf.release_unmounted store;
  check "Closing the final PDF viewer evicts its pages"
    (Atomic.get right_search && not (Hashtbl.mem Pdf.states 2)
     && not (Hashtbl.mem Pdf.image_cache key) && !(Pdf.image_cache_bytes) = 0)

let () =
  let binary = "\x89PNG\r\n\x1a\n\x00\xfe\xff" in
  let file = Ui_dom_native.clipboard_memory_file ~name:"image.png" ~mime:"image/png" binary in
  match (Browser_ui.file_buffer file).Js.Promise.state with
  | Js.Promise.Resolved payload ->
      check "Native clipboard image bytes survive the file snapshot"
        (Bytes.to_string payload = binary)
  | Js.Promise.Rejected error -> raise error
  | Js.Promise.Pending -> failwith "In-memory clipboard file should resolve immediately"

let () =
  if Sys.os_type = "Unix" then begin
    let clipboard = String.concat "\r\n"
      [ "# URI list"; "file:///tmp/caf%C3%A9%20%23.png"
      ; "file://localhost/tmp/a%2520.webm"; "file://remote/tmp/clip.wav"
      ; "https://example.com/clip.wav"; "file:///tmp/partial%00.wav"; "" ]
    in
    let expected = ["/tmp/café #.png"; "/tmp/a%20.webm"] in
    check "File clipboard imports local paths and decodes their escaping once"
      (Host_requests.clipboard_file_paths clipboard = expected
       && Host_requests.clipboard_file_paths ~gnome:true ("cut\n" ^ clipboard) = expected
       && Host_requests.clipboard_file_paths ~gnome:true clipboard = [])
  end

let () =
  if Host_platform.platform_code = 4 then begin
    let file = Filename.temp_file "native-picked-" ".png" in
    let pipe = file ^ ".wav" in
    Fun.protect ~finally:(fun () ->
      Sys.remove file;
      if Sys.file_exists pipe then Sys.remove pipe) (fun () ->
      Unix.mkfifo pipe 0o600;
      (* Keep the test nonblocking even if a regression opens the pipe. *)
      let pipe_fd = Unix.openfile pipe [Unix.O_RDWR; Unix.O_NONBLOCK] 0 in
      Fun.protect ~finally:(fun () -> Unix.close pipe_fd) (fun () ->
        let opens path =
          match Host_requests.open_linux_picked_file path with
          | Some fd -> Unix.close fd; true
          | None -> false in
        check "Linux picker opens regular files and rejects named pipes"
          (opens file && not (opens pipe))))
  end

let () =
  let image =
    match Host_math.png_bytes ~dark:false ~tex:"x" ~display:false () with
    | Some bytes ->
        Result.fold ~ok:Fun.id ~error:failwith (Host_image.decode bytes)
    | None -> failwith "Native inline math should produce PNG bytes"
  in
  let pixels = image.Lui_scene.ipix in
  let rec has_ink offset =
    offset < Bytes.length pixels
    && (Bytes.get_uint8 pixels offset > 0 || has_ink (offset + 4))
  in
  check "Native inline math produces visible text ink" (has_ink 3);
  print_endline "native inline math raster: OK"

let () =
  let base = "https://publish.example/site" in
  let graph = "10000000-0000-4000-8000-000000000001"
  and page = "10000000-0000-4000-8000-000000000002"
  and other = "10000000-0000-4000-8000-000000000003"
  and local = "00000000-0000-4000-8000-000000000004" in
  let target = Some (base ^ "/pages/" ^ graph ^ "/" ^ page) in
  List.iter (fun (url, expected) ->
    check "Unpublish is scoped to the selected page and graph"
      (Publish_view.unpublish_endpoint ~base ~graph_uuid:graph
         ~local_graph_uuid:(Some local) ~page_uuid:page url = expected))
    [ base ^ "/s/short-id", target
    ; base ^ "/page/" ^ graph ^ "/" ^ page, target
    ; base ^ "/page/" ^ local ^ "/" ^ page, Some (base ^ "/pages/" ^ local ^ "/" ^ page)
    ; "http://publish.example/site/page/" ^ graph ^ "/" ^ page, target
    ; "http://elsewhere.example/site/page/" ^ graph ^ "/" ^ page, None
    ; base ^ "/page/" ^ graph ^ "/" ^ other, None
    ; base ^ "/page/" ^ other ^ "/" ^ page, None
    ; "https://elsewhere.example/site/s/short-id", None ]

let () =
  check "Cloze cues use only the last separator"
    (Render_inline.cloze_answer_cue "a\\\\b\\\\c" = ("a\\\\b", Some "c")
     && Render_inline.cloze_answer_cue "answer" = ("answer", None)
     && Render_inline.cloze_answer_cue ("a" ^ String.make 3 '\\')
        = ("a", Some (String.make 1 '\\'))
     && Render_inline.cloze_answer_cue ("a" ^ String.make 2 '\\')
        = ("a", None))

let () =
  check "Zotero file URLs encode spaces and fragment characters"
    (Render_inline.zotero_file_url "/tmp/zotero/a b/#hash file.pdf"
     = "file:///tmp/zotero/a%20b/%23hash%20file.pdf");
  check "Zotero attachment paths reject parent traversal"
    (Render_inline.zotero_has_parent_segment "../secret.pdf"
     && Render_inline.zotero_has_parent_segment "sub/../secret.pdf"
     && Render_inline.zotero_has_parent_segment "sub\\..\\secret.pdf"
     && not (Render_inline.zotero_has_parent_segment "sub/..file.pdf"));
  check "Zotero file URLs use UTF-8 bytes and Windows drive syntax"
    (Render_inline.zotero_file_url "C:\\Zotero\\é #.pdf"
     = "file:///C:/Zotero/%C3%A9%20%23.pdf");
  check "Zotero file URLs preserve POSIX literal backslashes"
    (Render_inline.zotero_file_url "/tmp/zotero/a\\b #.pdf"
     = "file:///tmp/zotero/a%5Cb%20%23.pdf");
  check "Windows file URL paths expose their drive shape"
    (Pdf_assets.windows_drive_file_path "/C:/Zotero/a.pdf");
  check "Zotero macro arguments parse realistic quoted filenames"
    (Render_inline.zotero_edn_string "\"quoted file.pdf\"" = "quoted file.pdf");
  let path =
    if Sys.win32 then "C:\\Zotero\\a b\\#hash file.pdf"
    else "/tmp/zotero/a b/#hash file.pdf"
  in
  Pdf_assets.open_pdf_path (Render_inline.zotero_file_url path);
  check "Native Zotero PDFs retain their decoded path and registration source"
    (match !Pdf_state.current with
     | Some asset ->
         asset.Model.pdf_url = path
         && asset.Model.pdf_block_external_url = Some (Platform_native.resource_url path)
     | None -> false);
  check "Windows Zotero PDFs preserve explicitly selected share paths"
    (Pdf_assets.windows_zotero_share_path "file://%5C%5Cserver%5Cshare/a%20b.pdf"
     = Some "\\\\server\\share\\a b.pdf");
  Pdf_state.set_current None;
  print_endline "native Zotero file path handling: OK"

let () =
  let path =
    if Sys.win32 then "C:\\tmp\\café # %20.pdf" else "/tmp/café # %20.pdf"
  in
  let uri = Uri.of_string (Platform_native.resource_url path) in
  let src_with_host host = Uri.to_string (Uri.with_host uri (Some host)) in
  List.iter
    (fun (src, expected) ->
      Pdf_state.set_current None;
      Pdf_assets.open_inline_pdf ~src;
      check ("Native inline PDF resolves only absolute local file URLs: " ^ src)
        (Option.map (fun asset -> asset.Model.pdf_url) !Pdf_state.current
         = expected))
    [ Uri.to_string uri ^ "?download=1#page=2", Some path
    ; src_with_host "localhost", Some path
    ; src_with_host "remote.invalid", None
    ; "file:relative.pdf", None
    ; "file:///tmp/invalid%00.pdf", None
    ];
  Pdf_state.set_current None;
  List.iter
    (fun (src, expected) ->
      let resolved =
        match Pdf_assets.inline_pdf_reference ~windows:true src with
        | `Local_file uri -> Some (Uri.path uri)
        | `Graph_asset _ | `Unsupported -> None
      in
      check ("Windows inline PDF requires an explicit local drive: " ^ src)
        (resolved = expected))
    [ "file:///C:/docs/sample.pdf", Some "/C:/docs/sample.pdf"
    ; "file://C:/docs/sample.pdf", Some "/C:/docs/sample.pdf"
    ; "file:///docs/sample.pdf", None
    ; "file://localhost/docs/sample.pdf", None
    ; "file:////server/share/sample.pdf", None
    ]

let () =
  ignore (Bridge.take_requests ());
  Host.set_host_op (fun name payload ->
    Native_embed.platform_request (name ^ "\n" ^ payload))

let fixture_element_by_id = ref Ui_dom_native.ops.Ui_services.by_id

let icon_hooks = {Lui_paint.default_hooks with color_of=Theme_vars.color_of}

let () =
  let errors=ref [] in
  let expect label condition=if not condition then errors:=label::!errors in
  List.iter (fun text ->
    let payload=Js.Json.JObject ["clipboardData",Js.Json.JObject ["text",Js.Json.JString text]] in
    let event=Ui_dom_native.ev_of payload in
    expect "Native paste must preserve plain-text Unicode and literal markup"
      (event.Ui_services.clipboard_get "text/plain"=text);
    List.iter (fun mime ->
      expect ("Native paste must not mislabel plain text as " ^ mime)
        (event.Ui_services.clipboard_get mime=""))
      ["text/html";"text/rtf";"application/x-logseq-blocks"])
    ["";"plain text";"<b>café 中文 😀</b>"];
  let no_clipboard=Ui_dom_native.ev_of (Js.Json.JObject []) in
  expect "Non-clipboard events must not expose clipboard text"
    (no_clipboard.Ui_services.clipboard_get "text/plain"="");
  List.iter prerr_endline (List.rev !errors);
  check "Native clipboard MIME isolation" (!errors=[]);
  print_endline "native clipboard MIME isolation and Unicode preservation: OK"

let () =
  let value="<b>café 中文 😀</b>" in
  let event=Ui_dom_native.ev_of (Js.Json.JObject ["clipboardData",Js.Json.JObject
    ["text",Js.Json.JString value;
     "types",Js.Json.JArray [|Js.Json.JString "text/plain"|];
     "items",Js.Json.JArray [|Js.Json.JObject
       ["kind",Js.Json.JString "string";"type",Js.Json.JString "text/plain"]|];
     "files",Js.Json.JArray [|Js.Json.JObject
      ["name",Js.Json.JString "attachment.png";"type",Js.Json.JString "image/png";
       "size",Js.Json.JNumber 12.]|]]]) in
  let host_event=Ui_dom_native.ev_of (Js.Json.JObject
    ["clipboardData",Ui_dom_native.text_clipboard_data value]) in
  check "The native host clipboard packet must expose its actual plain-text metadata"
    (host_event.Ui_services.clipboard_snapshot ()=
      {Ui_services.clipboard_formats=["text/plain",value];
       clipboard_items=["string","text/plain"];clipboard_files=[]});
  let structured_items =
    [ "text/plain", "plain"
    ; "text/html", "<b>plain</b>"
    ; "application/logseq", "{:blocks []}" ]
  in
  let structured_event=Ui_dom_native.ev_of (Js.Json.JObject
    ["clipboardData",Ui_dom_native.mime_clipboard_data structured_items]) in
  check "The native host clipboard packet must round-trip structured MIME values"
    (structured_event.Ui_services.clipboard_get "text/plain"="plain"
     && structured_event.Ui_services.clipboard_get "text/html"="<b>plain</b>"
     && structured_event.Ui_services.clipboard_get "application/logseq"="{:blocks []}"
     && structured_event.Ui_services.clipboard_snapshot ()=
       {Ui_services.clipboard_formats=structured_items;
        clipboard_items=["string","text/plain";"string","text/html";
          "string","application/logseq"];
        clipboard_files=[]});
  let snapshot=event.Ui_services.clipboard_snapshot () in
  check "Native clipboard inspection must describe only the admitted text representation"
    (snapshot.Ui_services.clipboard_formats=["text/plain",value] &&
     snapshot.clipboard_items=["string","text/plain"]);
  check "Native clipboard inspection must preserve file metadata without reading contents"
    (snapshot.clipboard_files=["attachment.png","image/png",12.]);
  let png = Js.Json.JObject
    ["name",Js.Json.JString "image.png";"type",Js.Json.JString "image/png";
     "size",Js.Json.JNumber 8.;"data-b64",Js.Json.JString "iVBORw0KGgo="] in
  let file_event = Ui_dom_native.ev_of (Js.Json.JObject
    ["clipboardData",Ui_dom_native.mime_clipboard_data ~files:[png] structured_items]) in
  let file_snapshot = file_event.Ui_services.clipboard_snapshot () in
  check "Native clipboard packets expose pasted files alongside structured text"
    (file_event.Ui_services.has_files
     && List.map (fun file -> file.Ui_services.file_name) file_event.Ui_services.files = ["image.png"]
     && file_snapshot.clipboard_files = ["image.png","image/png",8.]
     && List.mem ("file","image/png") file_snapshot.clipboard_items
     && file_event.Ui_services.clipboard_get "text/html" = "<b>plain</b>");
  let empty=Ui_dom_native.ev_of (Js.Json.JObject []) in
  check "Non-clipboard native events must have empty inspection data"
    (empty.Ui_services.clipboard_snapshot ()=Ui_services.empty_clipboard_snapshot);
  print_endline "native clipboard inspection metadata: OK"

let () =
  let failures = ref [] in
  let expect label condition = if not condition then failures := label :: !failures in
  List.iter
    (fun (label, width, expected_w, expected_h) ->
      let store = Lui_store.create () in
      let backend =
        { backend_profile = profile MacOS GenericHost
        ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) }
      in
      let registry = Lui_extension.registry () in
      Logseq_el.register_all registry;
      Logseq_katex.register registry;
      Logseq_codemirror.register registry;
      Logseq_editor.register registry;
      let app =
        Lui_app.create_with_extensions backend registry () (fun () () -> ())
          (fun _ _ _ ->
            Lui_elements.column
              [ Render_inline.video_embed_shell ~macro_name:"youtube"
                  ~macro_id:"fixture" ~uuid:"video-test-block"
                  ~arguments:[ "fixture" ] ~occurrence:0 ?width
                  (Logseq_el.el ~tag:"iframe" []) ])
      in
      Fun.protect
        ~finally:(fun () -> ignore (Lui_app.dispose app))
        (fun () ->
          ignore (Lui_app.start app);
          ignore (Lui_app.flush app);
          let frame =
            List.find
              (fun id ->
                match Lui_store.string_prop store id "style-class" with
                | Some value ->
                  List.mem "video-embed-frame" (String.split_on_char ' ' value)
                | None -> false)
              (Lui_store.preorder store)
          in
          expect (label ^ " width prop")
            (Lui_store.string_prop store frame "width"
             = Some (string_of_int expected_w ^ "px"));
          expect (label ^ " height prop")
            (Lui_store.string_prop store frame "height"
             = Some (string_of_int expected_h ^ "px"));
          let layout = Lui_layout.create () in
          Lui_layout.sync ~scale:1. ~width:1440. ~height:900. layout store;
          match Lui_layout.rect layout frame with
          | Some rect ->
            expect (label ^ " frame layout")
              (abs_float (rect.Lui_scene.w -. float_of_int expected_w) < 0.01
               && abs_float (rect.Lui_scene.h -. float_of_int expected_h) < 0.01)
          | None -> expect (label ^ " frame rect") false))
    [ "default video embed", None, 560, 315
    ; "explicit-width video embed", Some 300, 300, 168 ];
  List.iter prerr_endline (List.rev !failures);
  check "Native video embed frame dimensions" (!failures = []);
  print_endline "native video embed frame dimensions: OK"

let () =
  let dimensions = Render_inline.media_preview_dimensions in
  check "Markdown image reservations respect metadata and exclude PDF links"
    (dimensions "![example](photo.jpg){:width 360, :height 225}" = Some (360,225)
     && dimensions "![example](photo.jpg)" = Some (250,187)
     && dimensions "![example](notes.pdf)" = None);
  check "Embed previews include the actual frame margins and resize argument"
    (dimensions "{{youtube abcdefghijk}}" = Some (560,323)
     && dimensions "{{video https://youtu.be/abcdefghijk, w=320}}" = Some (320,188));
  check "Hiccup media keeps its declared or default box before mounting"
    (dimensions {|[:iframe {:src "about:blank" :width 400 :height 240}]|} = Some (400,240)
     && dimensions {|[:iframe {:src "about:blank"}]|} = Some (300,150)
     && dimensions {|[:img {:src "example.png" :style {:width "40px" :height "80px"}}]|}
        = Some (40,80));
  let asset ext = {(Model.empty_block ~uuid:"asset" ~title:"" ~is_page:false) with
      Model.block_asset_type=Some ext; block_asset_width=Some 800;
      block_asset_height=Some 600; block_asset_resize=Some 200} in
  check "Asset previews and download placeholders share the mounted media dimensions"
    (Flat_outliner.media_box (asset "png") = Some (200,150)
     && Flat_outliner.media_box (asset "mp4") = Some (200,150)
     && Flat_outliner.media_box (asset "mp3") = Some (200,40))

let () =
  check "Video width rewrite follows the master macro contract"
    (Render_inline.update_video_macro_width_in_content
       "before {{youtube abc}} after" ~name:"youtube"
       ~arguments:[ "abc" ] ~occurrence:0 (Some 320)
     = "before {{youtube abc, w=320}} after"
     && Render_inline.update_video_macro_width_in_content
          "{{video https://x, autoplay=1, w=200, loop=1}}" ~name:"video"
          ~arguments:[ "https://x"; "autoplay=1"; "w=200"; "loop=1" ]
          ~occurrence:0 (Some 320)
        = "{{video https://x, w=320, autoplay=1, loop=1}}"
     && Render_inline.update_video_macro_width_in_content
          "{{youtube abc}} x {{youtube abc}}" ~name:"youtube"
          ~arguments:[ "abc" ] ~occurrence:1 (Some 320)
        = "{{youtube abc}} x {{youtube abc, w=320}}"
     && Render_inline.update_video_macro_width_in_content
          "{{youtube abc, w=320}}" ~name:"youtube"
          ~arguments:[ "abc"; "w=320" ] ~occurrence:0 None
        = "{{youtube abc}}"
     && Render_inline.update_video_macro_width_in_content
          "```clj\n{{youtube abc}}\n```\n{{youtube abc}}"
          ~name:"youtube" ~arguments:[ "abc" ] ~occurrence:0 (Some 320)
        = "```clj\n{{youtube abc}}\n```\n{{youtube abc, w=320}}"
     && Render_inline.update_video_macro_width_in_content
          "fencefirst\n```\n[^example]: {{youtube abc}}\n``` trailing\nfencemid {{youtube abc}} fencetail"
          ~name:"youtube" ~arguments:[ "abc" ] ~occurrence:0 (Some 320)
        = "fencefirst\n```\n[^example]: {{youtube abc}}\n``` trailing\nfencemid {{youtube abc, w=320}} fencetail")

let () =
  let store = Lui_store.create () in
  let backend =
    { backend_profile = profile MacOS GenericHost
    ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) }
  in
  let registry = Lui_extension.registry () in
  Logseq_el.register_all registry;
  Logseq_katex.register registry;
  Logseq_codemirror.register registry;
  let url = "https://example.invalid" in
  let app =
    Lui_app.create_with_extensions backend registry ()
      (fun () () -> ())
      (fun _ _ _ ->
        Lui_elements.row
          (Render_inline.parse ("[**Bold** {{function 1}}](" ^ url ^ ")")))
  in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
    ignore (Lui_app.start app);
    ignore (Lui_app.flush app);
    let nodes = Lui_store.preorder store in
    let link = List.find (fun id -> Lui_store.kind store id = "link") nodes in
    let rec has_label_text node value =
      Lui_store.string_prop store node "text" = Some value
      || List.exists (fun child -> has_label_text child value)
           (Lui_store.child_ids store node)
    in
    check "A rich inline link keeps both label runs within the clickable link"
      (Lui_store.string_prop store link "url" = Some url
       && has_label_text link "Bold"
       && has_label_text link "{{function 1}}"))

let () =
  let store = Lui_store.create () in
  let backend =
    { backend_profile = profile MacOS GenericHost
    ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) }
  in
  let registry = Lui_extension.registry () in
  Logseq_el.register_all registry;
  Logseq_katex.register registry;
  Logseq_codemirror.register registry;
  Logseq_editor.register registry;
  let uuid = "22222222-2222-4222-8222-222222222222" in
  let target = "Bracket Target" in
  let source = "before [[" ^ target ^ "]] after" in
  let model = { Model.initial with Model.repo = Some "native-reference-brackets-fixture" } in
  let previous_read_model = !Runtime.read_model
  and previous_model_source = !Runtime.model_source in
  Runtime.read_model := (fun () -> model);
  Render_inline.prime_ref_metas [ target, uuid ];
  let app =
    Lui_app.create_with_extensions backend registry model
      (fun _ next -> next)
      (fun _ ms _ ->
        Runtime.model_source := Some ms;
        Lui_elements.column
          [ Render.wrap source
          ; Lui_elements.paragraph ~as_:`Span ~truncate:true
              (Render_inline.parse ~table:true source) ])
  in
  Fun.protect
    ~finally:(fun () ->
      ignore (Lui_app.dispose app);
      Runtime.read_model := previous_read_model;
      Runtime.model_source := previous_model_source;
      Render_inline.invalidate_pull_caches ())
    (fun () ->
      ignore (Lui_app.start app);
      ignore (Lui_app.flush app);
      let rec text_of id =
        match Lui_store.string_prop store id "text" with
        | Some value -> value
        | None -> String.concat "" (List.map text_of (Lui_store.child_ids store id))
      in
      let snapshot () =
        Lui_store.preorder store
        |> List.filter (fun id ->
             Lui_store.string_prop store id "style-class" = Some "block-title-wrap"
             || Lui_store.kind store id = "paragraph")
        |> List.map (fun title ->
             let children = Lui_store.child_ids store title in
             ( List.filter_map (fun id ->
                 if Lui_store.kind store id = "link" then
                   Some (id, Lui_query.data_attr store id "data-uuid")
                 else None) children
             , List.filter (fun id ->
                 match Lui_store.string_prop store id "text" with
                 | Some value -> List.mem (String.trim value) [ "before"; "after" ]
                 | None -> false) children
             , String.concat "" (List.map text_of children) ))
      in
      let publish enabled =
        ignore (Lui_app.send app
          { model with graph_config =
              Wire.Map [ Wire.kw "ui/show-brackets?", Wire.Bool enabled ] });
        ignore (Lui_app.flush app)
      in
      let shown = snapshot () in
      check "Native title and paragraph keep the named reference link inline with its text"
        (List.length shown = 2
         && List.for_all (fun (links, texts, content) ->
              (match links with [ _, data_uuid ] -> data_uuid = Some uuid | _ -> false)
              && List.length texts = 2
              && content = source) shown);
      publish false;
      check "Hiding brackets keeps the reference link and its surrounding text nodes"
        (snapshot ()
         = List.map (fun (links, texts, _) ->
             links, texts, "before " ^ target ^ " after") shown);
      publish true;
      check "Showing brackets restores the delimiters around the same reference link"
        (snapshot () = shown))

let () =
  let store = Lui_store.create () in
  let backend =
    { backend_profile = profile MacOS GenericHost
    ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) }
  in
  let registry = Lui_extension.registry () in
  Logseq_el.register_all registry;
  Logseq_katex.register registry;
  Logseq_codemirror.register registry;
  Logseq_editor.register registry;
  let previous_model_source = !Runtime.model_source in
  let app =
    Lui_app.create_with_extensions backend registry Model.initial
      (fun model () -> model)
      (fun _ctx ms _ ->
        Runtime.model_source := Some ms;
        Lui_elements.column
          (Render_inline.parse
             {|before {{img https://example.invalid/hiccup.png, 120, 60, unitless}}
               {{img https://example.invalid/hiccup.png, "120px", "60px", pixels}}
               [:img.fallback {:src "https://example.invalid/hiccup.png" :width 120
                               :height 60 :style {:width 0 :height 90}}] after|}))
  in
  Fun.protect
    ~finally:(fun () ->
      ignore (Lui_app.dispose app);
      Runtime.model_source := previous_model_source)
    (fun () ->
      ignore (Lui_app.start app);
      ignore (Lui_app.flush app);
      ignore (Lui_app.flush app);
      List.iter
        (fun (cls, width, height) ->
          let image =
            List.find_opt
              (fun id ->
                Lui_store.kind store id = "image"
                && Lui_store.string_prop store id "style-class" = Some cls)
              (Lui_store.preorder store)
          in
          match image with
          | None -> failwith ("Native img macro must mount a typed image for " ^ cls)
          | Some id ->
              check "Native img macro uses the expanded URL"
                (Lui_store.string_prop store id "url"
                 = Some "https://example.invalid/hiccup.png");
              check ("Native img macro dimensions for " ^ cls)
                (Lui_store.int_prop store id "width" = width
                 && Lui_store.int_prop store id "height" = height))
        [ "unitless", None, None;
          "pixels", Some 120, Some 60;
          "fallback", Some 0, Some 60 ]);
  print_endline "native img macro typed image dimensions: OK"



let () =
  let module U = Lui_window.Ui in
  let module I = Lui_window.Input in
  let errors = ref [] in
  let expect label condition =
    if not condition then errors := label :: !errors
  in
  let caret_color = Lui_scene.color 9 18 27 255
  and selection_color = Lui_scene.color 40 90 180 100 in
  List.iter
    (fun scale ->
      List.iter
        (fun kind ->
          let store = Lui_store.create () in
          List.iter (Lui_store.apply_op store)
            [
              CreateNode (1, Root);
              CreateNode (2, kind);
              CreateNode (3, Button);
              InsertChild (1, 2, 0);
              InsertChild (1, 3, 1);
              SetProp (2, TextValue, StringValue "A中😀B");
              SetProp (2, FontSize, StringValue "14px");
              SetProp (2, LineHeight, StringValue "20px");
              SetProp (2, PaddingHorizontal, IntValue 12);
              SetProp (2, PaddingVertical, IntValue 0);
              SetProp (2, BorderWidth, IntValue 1);
              SetProp (2, BackgroundValue, StringValue "#ffffff");
            ];
          let ui = U.create () in
          U.set_scale ui scale;
          let rect =
            Lui_scene.rect (20. *. scale) (20. *. scale) (120. *. scale)
              (40. *. scale)
          in
          let rects = Lui_window.Rects.create () in
          Hashtbl.replace rects 2 rect;
          let scene =
            Lui_scene.create
              ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:512 ~h:512)
              ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:512 ~h:512)
          in
          let engine =
            Text_engine.create
              ~scene:(fun () -> scene)
              ~scale:(fun () -> scale)
              ~store:(fun () -> store)
          in
          Text_engine.bind_input engine ui;
          let paint now =
            ignore (Text_engine.tick_input engine ui ~now);
            Lui_paint.paint
              {
                Lui_paint.default_hooks with
                layout = (fun _ -> Lui_paint.placement_of_rect rect);
                state_of = U.state_of ui store;
                text_ops =
                  Text_engine.control_text_ops engine ~ui ~color_of:(function
                    | "foreground" | "var(--ls-primary-text-color)" ->
                        Some caret_color
                    | "var(--ls-selection-background-color)" ->
                        Some selection_color
                    | _ -> failwith "Unexpected input palette lookup");
              }
              store scene ~width:400 ~height:200 ~scale
              ~clear:(Lui_scene.color 0 0 0 0);
            scene.Lui_scene.ops
          in
          let fills color ops =
            List.filter_map
              (function
                | Lui_scene.Fill f when f.fcolor = color -> Some f.frect
                | _ -> None)
              ops
          in
          let key ?(mods = I.mods_none) key =
            ignore (U.handle ui store rects (I.Key_down (key, mods, false)))
          in
          let name =
            Printf.sprintf "kind=%s scale=%g " (Lui_store.kind store 2) scale
          in
          U.set_focused ui store 2;
          let caret = fills caret_color (paint 0.) in
          expect (name ^ "focused input has no caret") (List.length caret = 1);
          expect
            (name ^ "caret line height disagrees with its text")
            (List.for_all
               (fun (r : Lui_scene.rect) ->
                 abs_float (r.h -. (20. *. scale)) < 0.01)
               caret);
          ignore (U.handle ui store rects (I.Caret rect));
          expect
            (name ^ "candidate anchor refresh restarts the caret clock")
            (Text_engine.tick_input engine ui ~now:0.1 = None);
          expect
            (name ^ "caret disappears before its blink deadline")
            (fills caret_color (paint 0.49) <> []);
          expect
            (name ^ "caret does not blink")
            (fills caret_color (paint 0.5) = []);
          key I.Home;
          expect
            (name ^ "moving the caret does not reset its blink")
            (fills caret_color (paint 0.6) <> []);
          key ~mods:{ I.mods_none with shift = true } I.Arrow_right;
          let selected = fills selection_color (paint 0.7) in
          expect (name ^ "input selection has no highlight") (selected <> []);
          expect
            (name ^ "selected text ignores the application selection foreground")
            (List.exists
               (function
                 | Lui_scene.Glyphs glyphs -> glyphs.gcolor = caret_color
                 | _ -> false)
               scene.ops);
          expect
            (name ^ "selection blinks like a caret")
            (Text_engine.input_deadline engine = None);
          expect
            (name ^ "caret remains visible over a selected range")
            (fills caret_color scene.ops = []);
          expect
            (name ^ "selection begins before border and padding")
            (List.for_all
               (fun (r : Lui_scene.rect) -> r.x >= rect.x +. (13. *. scale))
               selected);
          let first_fill =
            List.find_index
              (function
                | Lui_scene.Fill f -> f.fcolor = selection_color | _ -> false)
              scene.ops
          and glyph =
            List.find_index
              (function Lui_scene.Glyphs _ -> true | _ -> false)
              scene.ops
          in
          expect
            (name ^ "selection paints over its text")
            (match (first_fill, glyph) with
            | Some a, Some b -> a < b
            | _ -> false);
          U.set_focused ui store 3;
          let blurred = paint 1. in
          expect
            (name ^ "blurred field retains edit paint")
            (fills caret_color blurred = []
            && fills selection_color blurred = []);
          expect
            (name ^ "blurred field keeps a blink timer")
            (Text_engine.input_deadline engine = None);
          List.iter
            (fun placeholder ->
              Lui_store.apply_op store (SetProp (2, TextValue, StringValue ""));
              Lui_store.apply_op store
                (SetProp (2, PlaceholderValue, StringValue placeholder));
              U.set_focused ui store 3;
              U.set_focused ui store 2;
              let empty = fills caret_color (paint 2.) in
              expect
                (name ^ "empty field or placeholder hides its caret")
                (List.length empty = 1);
              expect
                (name ^ "empty field caret uses placeholder width")
                (List.for_all
                   (fun (r : Lui_scene.rect) ->
                     abs_float (r.x -. rect.x -. (13. *. scale)) < 0.01)
                   empty))
            [ ""; "Search" ];
          Lui_store.apply_op store (SetProp (2, TextValue, StringValue "é👩🏽‍💻Z"));
          U.set_focused ui store 3;
          U.set_focused ui store 2;
          key I.Home;
          key I.Arrow_right;
          expect
            (name ^ "arrow splits a combining character")
            (U.caret ui = String.length "é");
          key I.Arrow_right;
          expect
            (name ^ "arrow splits an emoji grapheme")
            (U.caret ui = String.length "é👩🏽‍💻");
          let unicode = fills caret_color (paint 3.) in
          let shown =
            if kind = SecureField then Lui_paint.secure_mask "é👩🏽‍💻Z" else "é👩🏽‍💻Z"
          in
          let lay, x, y = Text_engine.text_layout engine 2 rect shown in
          let offset = if kind = SecureField then 6 else U.caret ui in
          let expected = Host_platform.Text.caret_rect lay offset in
          expect
            (name ^ "Unicode caret differs from the painted text")
            (List.exists
               (fun (r : Lui_scene.rect) ->
                 abs_float
                   (r.x -. x -. (expected.rx *. scale)
                    +. Text_engine.input_offset engine 2) < 0.01
                 && abs_float (r.y -. y -. (expected.ry *. scale)) < 0.01)
               unicode);
          if kind <> SecureField then begin
            Lui_store.apply_op store
              (SetProp (2, TextValue, StringValue (String.make 100 'W')));
            U.set_focused ui store 3;
            U.set_focused ui store 2;
            let long_caret = fills caret_color (paint 4.) in
            expect
              (name ^ "long input loses its caret outside its viewport")
              (List.length long_caret = 1
              && List.for_all
                   (fun (r : Lui_scene.rect) ->
                     r.x >= rect.x +. (13. *. scale)
                     && r.x +. r.w <= rect.x +. rect.w -. (13. *. scale))
                   long_caret);
            key I.Home;
            let home = fills caret_color (paint 4.1) in
            expect
              (name ^ "Home does not reveal the first character")
              (List.exists
                 (fun (r : Lui_scene.rect) ->
                   abs_float (r.x -. rect.x -. (13. *. scale)) < 0.01)
                 home)
          end;
          Lui_store.apply_op store (SetProp (2, TextValue, StringValue "ab"));
          U.set_focused ui store 3;
          U.set_focused ui store 2;
          key I.Home;
          key I.Arrow_right;
          ignore (U.handle ui store rects (I.Text_editing ("中", 1, 0)));
          let marked = paint 5. in
          expect
            (name ^ "preedit mutates the committed input")
            (U.shadow ui = "ab");
          expect
            (name ^ "preedit is missing its underline")
            (List.exists
               (function
                 | Lui_scene.Fill f ->
                     f.fcolor = caret_color && f.frect.h = scale
                     && f.frect.w > scale
                 | _ -> false)
               marked);
          expect
            (name ^ "preedit glyphs are missing or duplicated")
            (List.length scene.glyphs = 3);
          ignore (U.handle ui store rects (I.Text_editing ("中", 0, 1)));
          expect
            (name ^ "preedit cursor changes do not invalidate input paint")
            (Text_engine.tick_input engine ui ~now:5.05 = Some 2);
          expect
            (name ^ "preedit selection is not highlighted")
            (fills selection_color (paint 5.05) <> []);
          ignore (U.handle ui store rects (I.Text_input "中"));
          ignore (paint 5.1);
          expect
            (name ^ "IME commit does not replace the preedit once")
            (U.shadow ui = "a中b" && U.marked ui = "");
          Lui_store.apply_op store (SetProp (2, Enabled, BoolValue false));
          let disabled = paint 6. in
          expect
            (name ^ "disabled field draws an editing overlay")
            (fills caret_color disabled = []
            && fills selection_color disabled = []))
        [ TextField; Input; SearchField; SecureField; Textarea; Combobox ])
    [ 1.; 2. ];
  List.iter prerr_endline (List.rev !errors);
  check "Native ordinary input caret, selection, Unicode and composition paint"
    (!errors = []);
  print_endline
    "native ordinary input caret, selection, Unicode and composition paint: OK"


let () =
  Gc.full_major ();
  let before = Gc.allocated_bytes () in
  for _ = 1 to 10000 do ignore (Sys.opaque_identity (Theme_vars.resolve_value "foreground")) done;
  let allocated = (Gc.allocated_bytes () -. before) /. 10000. in
  Printf.printf "native literal theme resolution allocated %.1f bytes/read\n%!" allocated;
  check "Literal theme lookups must not allocate parsing buffers" (allocated <= 64.)

let () =
  let empty = Hashtbl.create 0 in
  let root = Theme_vars.compute ~parent:empty
      ["--base", "#010203"; "--saved", "var(--base)"] in
  let child = Theme_vars.compute ~parent:root ["--base", "#040506"] in
  check "Inherited variables retain the parent's computed value"
    (Hashtbl.find_opt child "--saved" = Some "#010203");
  let child = Theme_vars.compute ~parent:root ["--base", "var(--saved)"] in
  check "References across computed scopes do not create cycles"
    (Hashtbl.find_opt child "--base" = Some "#010203");
  let cycle = Theme_vars.compute ~parent:empty
      ["--one", "var(--two, #111111)"; "--two", "var(--one, #222222)";
       "--safe", "var(--one, #333333)"; "--present", "#444444";
       "--unused-cycle", "var(--present, var(--unused-cycle))"] in
  check "Cycles remain invalid even when their references provide fallbacks"
    (not (Hashtbl.mem cycle "--one") && not (Hashtbl.mem cycle "--two"));
  check "Fallback references participate in dependency cycles"
    (not (Hashtbl.mem cycle "--unused-cycle"));
  check "An external reference can fall back from a cyclic property"
    (Hashtbl.find_opt cycle "--safe" = Some "#333333");
  let chain = List.init 32 (fun index ->
      "--chain-" ^ string_of_int index, if index = 31 then "#010203"
      else "var(--chain-" ^ string_of_int (index + 1) ^ ")") in
  check "Valid dependency chains have no arbitrary depth cutoff"
    (Hashtbl.find_opt (Theme_vars.compute ~parent:empty chain) "--chain-0" = Some "#010203");
  let child = Theme_vars.compute ~parent:root
      ["--base", "var(--absent)"; "--empty", ""; "--empty-alias", "var(--empty, #ffffff)"] in
  check "An invalid declaration shadows the inherited property"
    (not (Hashtbl.mem child "--base"));
  check "An empty custom property remains distinct from an invalid property"
    (Hashtbl.find_opt child "--empty-alias" = Some "");
  print_endline "native CSS variable inheritance and dependency cycles: OK"

let () =
  Theme_vars.set_var "--test-unbound-color" "var(--test-missing-color)";
  check "A guaranteed-invalid custom property must use the caller fallback"
    (Theme_vars.color_of "var(--test-unbound-color, #010203)"
     = Some (Lui_scene.color 1 2 3 255));
  Hashtbl.remove Theme_vars.light_overrides "--test-unbound-color";
  Theme_vars.rebuild Lui_theme.Light

let () =
  List.iter (fun mode ->
    let snapshot = Ui_theme.snapshot mode in
    Theme_vars.install_snapshot (Yojson.Safe.to_string (`Assoc
      ["mode", `String (if mode = Ui_theme.Dark then "dark" else "light");
       "vars", `Assoc (List.map (fun (key,value) -> key,`String value) snapshot.vars)]));
    Theme_vars.set_dark (mode = Ui_theme.Dark);
    List.iter (fun accent ->
      Theme_vars.set_accent accent;
      List.iter (fun name ->
        check ("Native semantic color ignores shared theme: " ^ accent ^ "/" ^ name)
          (Theme_vars.color_of name = Theme_vars.color_of ("var(--lui-" ^ name ^ ")")))
        ["background"; "foreground"; "card"; "card-foreground"; "primary";
         "primary-foreground"; "secondary"; "secondary-foreground"; "accent";
         "accent-foreground"; "muted-foreground"; "destructive";
         "destructive-foreground"; "success"; "success-foreground"; "warning";
         "warning-foreground"; "error"; "error-foreground"; "input"; "ring"; "border"])
      ["none"; "logseq"; "orange"; "blue"])
    [Ui_theme.Light;Ui_theme.Dark];
  Theme_vars.set_accent "logseq";
  Theme_vars.set_dark false;
  print_endline "native shared semantic palette: OK"

let () =
  List.iter (fun mode ->
    let snapshot = Ui_theme.snapshot mode in
    Theme_vars.install_snapshot (Yojson.Safe.to_string (`Assoc
      ["mode", `String (if mode = Ui_theme.Dark then "dark" else "light");
       "vars", `Assoc (List.map (fun (key,value) -> key,`String value) snapshot.vars)]));
    Theme_vars.set_dark (mode = Ui_theme.Dark);
    List.iter (fun accent ->
      Theme_vars.set_accent accent;
      List.iter (fun name ->
        check ("Semantic control color must use its shared CSS channel: " ^ accent ^ "/" ^ name)
          (Theme_vars.color_of name = Theme_vars.color_of ("hsl(var(--" ^ name ^ "))")))
        ["background"; "foreground"; "card"; "card-foreground"; "primary";
         "primary-foreground"; "secondary"; "secondary-foreground"; "accent";
         "accent-foreground"; "muted-foreground"; "destructive";
         "destructive-foreground"; "input"; "ring"; "border"])
      ["logseq"; "orange"; "blue"])
    [Ui_theme.Light;Ui_theme.Dark];
  Theme_vars.set_accent "logseq";
  Theme_vars.set_dark false;
  print_endline "native stylesheet semantic control channels: OK"


let () =
  let failures = ref [] in
  let expect label condition = if not condition then failures := label :: !failures in
  List.iter (fun mode ->
    let snapshot = Ui_theme.snapshot mode in
    Theme_vars.install_snapshot (Yojson.Safe.to_string (`Assoc
      ["mode",`String (if mode=Ui_theme.Dark then "dark" else "light");
       "vars",`Assoc (List.map (fun (k,v) -> k,`String v) snapshot.vars)]));
    Theme_vars.set_dark (mode=Ui_theme.Dark);
    List.iter (fun accent ->
      Theme_vars.set_accent accent;
      List.iter (fun scale ->
        List.iter (fun checked ->
          List.iter (fun owner ->
          let painted = ref [] and changes = ref [] in
          let host = Lui_host.create
            ~hooks:{Lui_paint.default_hooks with color_of=Theme_vars.color_of}
            ~layout:(module Lui_layout)
            ~renderer:{Lui_host.name="switch-theme-test";render=(fun scene -> painted:=scene.Lui_scene.ops;Bytes.empty)}
            ~width:(int_of_float (80.*.scale)) ~height:(int_of_float (40.*.scale)) ~scale () in
          let app = Lui_app.create (Lui_host.backend host (profile MacOS GenericHost)) checked
            (fun _ value -> value) (fun _ model send -> Lui_elements.column
              [reactive (fun current ->
                 let on_checked value = changes := value :: !changes;ignore (send value) in
                 if owner="settings" then
                   Settings_controls.switch_el ~key:"themed-switch" ~on:current ~on_checked
                 else Plugins_view.switch_btn ~checked:current ~on_toggle:on_checked) model]) in
          ignore (Lui_app.start app);ignore (Lui_app.flush app);ignore (Lui_host.repaint host);
          let thumb_color = Theme_vars.color_of "#ffffff"
          and track_color = Theme_vars.color_of (if checked then "hsl(var(--primary))" else "var(--lx-gray-07, hsl(var(--input)))") in
          let fills = List.filter_map (function Lui_scene.Fill f -> Some f | _ -> None) !painted in
          expect "Shared switch must paint the reference twelve-point themed thumb"
            (List.exists (fun f -> abs_float (f.Lui_scene.frect.w-.12.*.scale)<0.01
              && abs_float (f.frect.h-.12.*.scale)<0.01 && Some f.fcolor=thumb_color
              && abs_float (f.frect.x-.(if checked then 17. else 3.)*.scale)<0.01) fills);
          expect "Shared switch track must use the accent or neutral track color"
            (List.exists (fun f -> abs_float (f.Lui_scene.frect.w-.32.*.scale)<0.01
              && abs_float (f.frect.h-.18.*.scale)<0.01 && Some f.fcolor=track_color) fills);
          let switch = List.find (fun id -> Lui_store.kind (Lui_host.store host) id="switch")
              (Lui_store.preorder (Lui_host.store host)) in
          ignore (Lui_app.dispatch_event app (ToggleChanged (switch,not checked)));
          ignore (Lui_app.flush app);
          expect "Shared switch must forward its next boolean state exactly once" (!changes=[not checked]);
          let module W = Lui_window in
          let ui = W.Ui.create () and rects = W.Rects.create () in
          W.Ui.set_scale ui scale;
          let store = Lui_host.store host in
          List.iter (fun id -> Option.iter (Hashtbl.replace rects id)
            (Lui_host.layout_rect host id)) (Lui_store.preorder store);
          let r = Option.get (Lui_host.layout_rect host switch) in
          List.iter (fun fraction ->
            changes := [];
            let next = not (Lui_store.bool_prop store switch "checked") in
            let x = (r.x+.fraction*.r.w)/.scale and y = (r.y+.r.h/.2.)/.scale in
            let deliver = List.iter (function W.Dispatch event ->
              ignore (Lui_app.dispatch_event app event) | _ -> ()) in
            let down = W.Ui.handle ui store rects (W.Input.Button_down (x,y,W.Input.Left,1,W.Input.mods_none)) in
            deliver down;
            let up = W.Ui.handle ui store rects (W.Input.Button_up (x,y,W.Input.Left,W.Input.mods_none)) in
            deliver up;
            ignore (Lui_app.flush app);
            expect "Every visible part of the switch must deliver one toggle"
              (!changes=[next])) [0.1;0.5;0.9];
          ignore (Lui_app.dispose app)) ["settings";"plugins"]) [false;true]) [1.;2.])
      ["logseq";"blue";"orange"]) [Ui_theme.Light;Ui_theme.Dark];
  Theme_vars.set_accent "logseq";Theme_vars.set_dark false;
  List.iter prerr_endline (List.rev !failures);
  check "Shared switch theme and geometry parity" (!failures=[]);
  print_endline "native shared switch themes and geometry: OK"

let () =
  let failures = ref [] in
  let expect message condition = if not condition then failures := message :: !failures in
  let host = Lui_host.create ~hooks:Lui_paint.default_hooks
    ~layout:(module Lui_layout) ~measure:(fun _ _ _ _ -> Some (80.,20.))
    ~renderer:{Lui_host.name="menu-chrome-test"; render=(fun _ -> Bytes.empty)}
    ~width:1440 ~height:932 ~scale:1. () in
  let app = Lui_app.create (Lui_host.backend host (profile MacOS GenericHost)) ()
    (fun () () -> ()) (fun _ _ _ ->
      Lui_elements.column
        [Lui_elements.button ~height:32 ~text:"Menu" [];
         Ui_components.menu_card ~key:"chrome-menu" ~anchor:`below
           ~anchor_alignment:`end_ ~on_dismiss:(fun _ -> ())
           (List.init 11 (fun i -> Menu_item.dropdown_el ~key:(string_of_int i)
              ~label:(string_of_int i) ~on_click:ignore ()));
         Ui_components.menu_surface
           (Lui_elements.popover ~key:"point-menu" ~target:(At (100.,40.)) ~role:`menu
              ~width:256
              [Menu_item.el ~key:"point-item" ~label:"Action" ~on_click:ignore ()]);
         Ui_components.menu_surface
           (Lui_elements.popover ~key:"check-menu" ~target:(At (400.,40.)) ~role:`menu
              ~min_width:128
              [Views_popup.menu_level ~pid:9201 ~cls:"" ~register:ignore
                 [Views_popup.MCheck ("Page name",true,ignore)]])]) in
  ignore (Lui_app.start app); ignore (Lui_app.flush app);
  let store = Lui_host.store host in
  let menu = List.find (fun id -> Lui_store.kind store id="dropdown-menu")
    (Lui_store.preorder store) in
  let item = List.find (fun id -> Lui_store.kind store id="menu-item")
    (Lui_store.preorder store) in
  List.iter (fun mode ->
    let snapshot = Ui_theme.snapshot mode in
    Theme_vars.install_snapshot (Yojson.Safe.to_string (`Assoc
      ["mode",`String (if mode=Ui_theme.Dark then "dark" else "light");
       "vars",`Assoc (List.map (fun (k,v) -> k,`String v) snapshot.vars)]));
    Theme_vars.set_dark (mode=Ui_theme.Dark);
    List.iter (fun (name,state) ->
      let ink = ref None in
      let scene = Lui_scene.create
        ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:1 ~h:1)
        ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:1 ~h:1) in
      let item_rect = Lui_scene.rect 0. 0. 200. 32. in
      Lui_paint.paint {Lui_paint.default_hooks with
        color_of=Theme_vars.color_of;
        layout=(fun id -> Lui_paint.placement_of_rect
          (if id=item then item_rect else Lui_scene.rect 0. 0. 240. 400.));
        state_of=(fun id -> if id=item then state else Lui_paint.state_neutral);
        text_ops=(fun id _ color _ -> if id=item then ink:=Some color; [])}
        store scene ~width:1440 ~height:932 ~scale:1.
        ~clear:(Lui_scene.color 255 255 255 255);
      let expected = Option.get (Theme_vars.color_of "var(--lx-gray-05, hsl(var(--muted)))") in
      expect ("Menu " ^ name ^ " paints an incorrect neutral highlight")
        (List.exists (function Lui_scene.Fill f -> f.frect=item_rect && f.fcolor=expected
           | _ -> false) scene.ops = (name<>"checked without highlight"));
      expect ("Menu " ^ name ^ " inverts its foreground on a neutral highlight")
        (!ink=Theme_vars.color_of "foreground"))
      ["pointer",{Lui_paint.state_neutral with hovered=true};
       "keyboard",{Lui_paint.state_neutral with hovered=true;focused=true;selected=true};
       "checked without highlight",{Lui_paint.state_neutral with selected=true}])
    [Ui_theme.Light;Ui_theme.Dark];
  ignore (Lui_host.repaint host);
  let point_menu = List.find (fun id -> Lui_store.kind store id="popover")
    (Lui_store.preorder store) in
  let point_item = List.hd (Lui_store.child_ids store point_menu) in
  let point_box = Option.get (Lui_host.layout_rect host point_menu)
  and point_row = Option.get (Lui_host.layout_rect host point_item) in
  expect "A point menu loses the shared card's five-point content inset"
    (abs_float (point_row.x -. point_box.x -. 5.) < 0.1
     && abs_float (point_row.y -. point_box.y -. 5.) < 0.1);
  let checkbox = List.find (fun id ->
    Lui_store.string_prop store id "accessibility-identifier"=Some "vp9201-i0")
    (Lui_store.preorder store) in
  let checkbox_text = Lui_paint.text_placement_of store checkbox in
  expect "Checkbox menu text does not reserve the reference leading check slot"
    (checkbox_text.tp_pad_left=32. && checkbox_text.tp_pad_right=8.);
  let full = Option.get (Lui_host.layout_rect host menu) in
  expect "An ordinary menu truncates entries despite available window height" (full.h >= 360.);
  Lui_host.resize host ~width:1440 ~height:200 ~scale:1.;
  ignore (Lui_host.repaint host);
  let small = Option.get (Lui_host.layout_rect host menu) in
  expect "A menu loses its five-point resized viewport clearance"
    (small.h <= 190. && small.y >= 5. && small.y+.small.h <= 195.);
  ignore (Lui_app.dispose app);
  Theme_vars.set_dark false;
  List.iter prerr_endline (List.rev !failures);
  check "Shared menu highlight and available-height parity" (!failures=[]);
  print_endline "native shared menu chrome: OK"

let () =
  let failures = ref [] in
  let expect message condition =
    if not condition then failures := message :: !failures
  in
  let label = "Columns visibility" in
  List.iter (fun scale ->
    List.iter (fun kind ->
      let previous_context = !Popups_state.active in
      let host = Lui_host.create ~hooks:Lui_paint.default_hooks
        ~layout:(module Lui_layout)
        ~measure:(fun _ value _ _ ->
          Some (float_of_int (String.length value) *. 7. *. scale, 20. *. scale))
        ~renderer:{Lui_host.name="submenu-label-test";render=(fun _ -> Bytes.empty)}
        ~width:1440 ~height:932 ~scale () in
      let app = Lui_app.create (Lui_host.backend host (profile MacOS GenericHost)) ()
        (fun () () -> ()) (fun context _ _ ->
          let contents =
            if kind="view" then
              Views_popup.menu_level ~pid:9200 ~cls:"" ~register:ignore
                [Views_popup.MSub (label,[])]
            else
              let st = Popups_state.make context.Lui_ui.ui_scheduler in
              Popups_view.cm_item_el st
                (Signal.value (Signal.state context.Lui_ui.ui_scheduler
                  (0,Popups_state.Ci_sub (label,Popups_state.Sub_menu []))))
          in
          Ui_components.menu_surface
            (Lui_elements.popover ~target:(At (100.,40.)) ~role:`menu ~min_width:128
               [contents])) in
      ignore (Lui_app.start app);ignore (Lui_app.flush app);
      ignore (Lui_host.repaint host);
      let store = Lui_host.store host in
      let ids = Lui_store.preorder store in
      let find f = List.find f ids in
      let row = find (fun id -> Lui_store.kind store id="menu-item")
      and arrow = find (fun id -> Lui_store.kind store id="icon"
        && Lui_store.string_prop store id "name"=Some "app:chevron-right") in
      let text = find (fun id -> Lui_store.string_prop store id "text"=Some label) in
      let rect id = Option.get (Lui_host.layout_rect host id) in
      let row_box=rect row and arrow_box=rect arrow and text_box=rect text in
      let near a b = abs_float (a -. b) < 0.1 *. scale in
      let prefix=Printf.sprintf "%s submenu at %gx: " kind scale in
      expect (prefix ^ "label and arrow are missing from the intrinsic row width")
        (near row_box.w ((float_of_int (String.length label) *. 7. +. 32.) *. scale));
      expect (prefix ^ "chevron differs from the reference sixteen-point square")
        (near arrow_box.w (16. *. scale) && near arrow_box.h (16. *. scale));
      expect (prefix ^ "label does not fit before the chevron")
        (near text_box.x (row_box.x +. 8. *. scale)
         && near text_box.w (float_of_int (String.length label) *. 7. *. scale)
         && text_box.x +. text_box.w <= arrow_box.x +. 0.1 *. scale);
      expect (prefix ^ "chevron is not inside the trailing eight-point inset")
        (near (arrow_box.x +. arrow_box.w) (row_box.x +. row_box.w -. 8. *. scale));
      expect (prefix ^ "row height differs from the reference thirty-two points")
        (near row_box.h (32. *. scale));
      ignore (Lui_app.dispose app);
      Popups_state.active:=previous_context)
      ["view";"block"])
    [1.;2.];
  List.iter prerr_endline (List.rev !failures);
  check "Native submenu label and indicator geometry" (!failures=[]);
  print_endline "native submenu label and indicator geometry: OK"

let () =
  let failures = ref [] in
  let expect message condition = if not condition then failures := message :: !failures in
  let shared = Js.Json.JString "row item" in
  let element = Js.Json.JObject
    ["tag",Js.Json.JString "div"; "class",shared; "class",Js.Json.JString "later"] in
  expect "Property lookup changed duplicate-key precedence"
    (Dom_ext.prop "class" element == shared);
  expect "Property lookup changed missing fields" (Dom_ext.prop "missing" element = Js.Json.JNull);
  let retained = Js.Json.JObject
    ["id",Js.Json.JString "retained-trigger";
     "attrs",Js.Json.JObject ["aria-label",Js.Json.JString "Trigger"]] in
  expect "Native attribute reads must expose the canonical retained identifier"
    (Dom_ext.get_attribute retained "id" = Some "retained-trigger");
  expect "Reading a retained identifier must preserve ordinary attributes"
    (Dom_ext.get_attribute retained "aria-label" = Some "Trigger");
  expect "An unauthored identifier must remain absent"
    (Dom_ext.get_attribute (Js.Json.JObject
      ["id",Js.Json.JString "";"attrs",Js.Json.JObject []]) "id" = None);
  List.iter (fun value ->
    expect "Property lookup accepts a nonobject as an object"
      (Dom_ext.prop "class" value = Js.Json.JNull))
    [Js.Json.JNull; Js.Json.JString "text"; Js.Json.JBoolean true; Js.Json.JArray [||]];
  let measure name f =
    Gc.full_major ();
    let before = Gc.allocated_bytes () in
    for _ = 1 to 10000 do ignore (Sys.opaque_identity (f ())) done;
    let per_read = (Gc.allocated_bytes () -. before) /. 10000. in
    Printf.printf "native %s allocated %.3f bytes/read\n%!" name per_read;
    expect (name ^ " allocates temporary property wrappers") (per_read < 1.) in
  measure "raw property" (fun () -> Dom_ext.prop "class" element);
  measure "plain class" (fun () -> Dom_ext.class_string element);
  expect "Class matching lost token boundaries"
    (Dom_ext.has_class element "row" && Dom_ext.has_class element "item"
     && not (Dom_ext.has_class element "row item") && not (Dom_ext.has_class element "ow"));
  List.iter (fun class_value ->
    let element = Js.Json.JObject
      ["class",class_value; "attrs",Js.Json.JObject ["class",Js.Json.JString "from-attrs"]] in
    expect "Class lookup lost attributes when its direct value is empty or invalid"
      (Dom_ext.class_string element = "from-attrs"))
    [Js.Json.JNull; Js.Json.JNumber 2.; Js.Json.JString ""];
  expect "Class lookup changed missing class semantics"
    (Dom_ext.class_string (Js.Json.JObject []) = "");
  let node = 987654 in
  let element = Js.Json.JObject ["node-id",Js.Json.JNumber (float node); "class",shared] in
  Fun.protect ~finally:(fun () -> Hashtbl.remove Dom_ext.overlays node) (fun () ->
    let overlay = Dom_ext.overlay_get node in
    overlay.Dom_ext.o_class <- Some "replacement";
    let unrelated = Js.Json.JObject
      ["node-id",Js.Json.JNumber (float (node+1)); "class",shared] in
    measure "class with active overlay" (fun () -> Dom_ext.class_string element);
    measure "class beside active overlay" (fun () -> Dom_ext.class_string unrelated);
    measure "missing attribute with active overlay"
      (fun () -> Dom_ext.overlay_attr element "data-missing");
    measure "attribute beside active overlay"
      (fun () -> Dom_ext.overlay_attr unrelated "data-missing");
    Hashtbl.replace overlay.o_attrs "data-state" (Some "changed");
    expect "Attribute overlay lost its replacement"
      (Dom_ext.overlay_attr element "data-state" = Some (Some "changed"));
    Hashtbl.replace overlay.o_attrs "data-state" None;
    expect "Attribute overlay lost its removal tombstone"
      (Dom_ext.overlay_attr element "data-state" = Some None);
    expect "An overlay without a node id affected unrelated snapshots"
      (Dom_ext.overlay_attr (Js.Json.JObject []) "data-state" = None);
    expect "An invalid overlay node id matched a real node"
      (Dom_ext.overlay_attr (Js.Json.JObject ["node-id",Js.Json.JString "invalid"])
         "data-state" = None);
    expect "A class lookup ignored an overlay replacement"
      (Dom_ext.has_class element "replacement" && not (Dom_ext.has_class element "row"));
    overlay.o_class <- Some "";
    expect "An empty class overlay exposed the snapshot class"
      (Dom_ext.class_string element = ""));
  List.iter prerr_endline (List.rev !failures);
  check "Native property lookup semantics and allocation" (!failures = []);
  print_endline "native property lookup allocation: OK"

let () =
  List.iter (fun (title,reference,expected) ->
    check "Block reference search changed substring semantics"
      (Tree.contains_sub title reference = expected))
    ["","",true; "title","",true; "","[[ref]]",false;
     "before [[ref]] after","[[ref]]",true; "((ref))","[[ref]]",false;
     "[[ref]] suffix","[[ref]]",true; "prefix [[ref]]","[[ref]]",true;
     "aaaaab","aaab",true; "aaa","aaaa",false;
     "é [[引用]] text","[[引用]]",true;
     "a\000b","\000b",true];
  let title = String.make 32768 'x' in
  let reference = "[[8fb00cfb-ec54-48e8-8523-323635577438]]" in
  let with_reference = title ^ reference in
  List.iter (fun (name,title,expected) ->
    Gc.full_major ();
    let before = Gc.allocated_bytes () in
    for _ = 1 to 20 do
      check "Long block reference search changed its result"
        (Tree.contains_sub title reference = expected)
    done;
    let allocated = (Gc.allocated_bytes () -. before) /. 20. in
    Printf.printf "native block reference %s allocated %.0f bytes/search\n%!" name allocated;
    check "Block reference search copies text at each candidate position"
      (allocated < 512.))
    ["missing",title,false; "trailing",with_reference,true];
  print_endline "native block reference search allocation: OK"

let transport_batches () =
  let payload = "\n\t\"你好\"\\" ^ String.make 1024 'x' in
  let children = List.concat_map (fun i ->
    let id = 900001+i in
    [CreateNode (id, Text); SetProp (id, TextValue, StringValue payload);
     InsertChild (900000, id, i)]) (List.init 512 Fun.id) in
  [{generation=1; ops=CreateNode (900000, Column) :: children};
   {generation=2; ops=[SetProp (900001, TextValue, StringValue "updated");
     SetProp (900001, Enabled, BoolValue false);
     SetProp (900001, Opacity, FloatValue 0.625);
     SetProp (900001, WidthValue, IntValue 42)]}]

let () =
  let expected = transport_batches () in
  Native_embed.with_entry_lock (fun () ->
    Queue.clear Native_embed.pending_batches;
    List.iter (fun batch -> ignore (Native_embed.enqueue_batch batch)) expected);
  let actual = Native_embed.pump () in
  check "In-process transport changed batch order, generations, or values" (actual=expected);
  let store = Lui_store.create () in
  List.iter (Lui_store.apply_batch store) actual;
  check "Transport lost a later text update"
    (Lui_store.string_prop store 900001 "text" = Some "updated");
  check "Transport lost mounted children" (Lui_store.node_count store=513);
  check "Empty in-process transport changed its no-work result" (Native_embed.pump ()=[]);
  print_endline "native typed patch queue: OK"

let () =
  let batches = transport_batches () in
  let allocated = Native_embed.with_entry_lock (fun () ->
    Queue.clear Native_embed.pending_batches;
    let before = Gc.allocated_bytes () in
    List.iter (fun batch -> ignore (Native_embed.enqueue_batch batch)) batches;
    ignore (Native_embed.take_patches ());
    Gc.allocated_bytes () -. before) in
  Printf.printf "native in-process patch transport allocated %.0f bytes\n%!" allocated;
  check "In-process patch transport copies or serializes the batch payload"
    (allocated <= 65_536.);
  check "In-process transport retained already consumed batches"
    (Queue.is_empty Native_embed.pending_batches);
  print_endline "native patch allocation: OK"

let () =
  let before = Gc.allocated_bytes () in
  ignore (Option.get (Icon_data.get "menu-2"));
  let allocated = Gc.allocated_bytes () -. before in
  Printf.printf "native icon startup allocated %.0f bytes\n%!" allocated;
  check "Native icons still parse or retain the source JSON at startup"
    (allocated < 100_000.)

let rec json_of_yojson = function
  | `Null -> Json.Null
  | `Bool b -> Json.Bool b
  | `Int n -> Json.Number (float_of_int n)
  | `Intlit s -> Json.Number (float_of_string s)
  | `Float f -> Json.Number f
  | `String s -> Json.String s
  | `List xs -> Json.Array (Array.of_list (List.map json_of_yojson xs))
  | `Assoc kvs -> Json.Object (List.map (fun (k,v) -> k,json_of_yojson v) kvs)

let () =
  let source = In_channel.with_open_bin (Sys.getenv "LOGSEQ_ICON_DATA") In_channel.input_all in
  let expected = match Yojson.Safe.from_string source with
    | `Assoc entries -> entries | _ -> failwith "Invalid bundled icon fixture" in
  check "Compiled native icons lost bundled names"
    (List.sort String.compare (Array.to_list (Icon_data.keys ()))
     = List.sort String.compare (List.map fst expected));
  List.iter (fun (name,value) ->
    check ("Compiled icon differs from bundled data: " ^ name)
      (Icon_data.get name = Some (Icon_tabler_data.decode_children (json_of_yojson value)))) expected;
  let first = Option.get (Icon_data.get "menu-2") in
  let before = Gc.allocated_bytes () in
  for _ = 1 to 1000 do
    check "Repeated icon lookup does not reuse compiled data"
      (Option.get (Icon_data.get "menu-2") == first)
  done;
  check "Warm icon lookup still decodes data"
    (Gc.allocated_bytes () -. before < 32_000.);
  check "Missing icon unexpectedly resolves" (Icon_data.get "absent-native-icon" = None);
  check "Before-first icon name unexpectedly resolves" (Icon_data.get "" = None);
  check "After-last icon name unexpectedly resolves" (Icon_data.get "zzzzzzzz" = None);
  print_endline "native compiled icon data: OK"

let () =
  let snapshot = Ui_theme.snapshot Ui_theme.Light in
  Theme_vars.install_snapshot (Yojson.Safe.to_string (`Assoc
    ["mode",`String "light";
     "vars",`Assoc (List.map (fun (key,value) -> key,`String value) snapshot.Ui_theme.vars)]));
  let store = Lui_store.create () in
  List.iter (Lui_store.apply_op store)
    [CreateNode (1, Text);
     SetProp (1, FontSize, StringValue "var(--ls-page-title-size, 32px)")];
  check "Native titles ignore the production theme's 36-point size"
    (Host_platform.Text.size (Text_engine.font_of store 1) = 36.);
  Lui_store.apply_op store (SetProp (1, FontSize, StringValue "var(--missing-font-size, 18px)"));
  check "An absent font token must use its declared CSS fallback"
    (Host_platform.Text.size (Text_engine.font_of store 1) = 18.);
  Theme_vars.install_snapshot (Yojson.Safe.to_string (`Assoc
    ["mode",`String "light";
     "vars",`Assoc ["--font-alias",`String "var(--font-target)";
                    "--font-target",`String "22px";
                    "--font-code",`String "monospace"]]));
  Lui_store.apply_op store (SetProp (1, FontSize, StringValue "var(--font-alias, 14px)"));
  check "Native text ignores nested theme font aliases"
    (Host_platform.Text.size (Text_engine.font_of store 1) = 22.);
  Lui_store.apply_op store (SetProp (1, FontFamily, StringValue "var(--font-code, sans-serif)"));
  let mono = Text_engine.font_of store 1 in
  let narrow,_ = Host_platform.Text.measure mono "iiii" in
  let wide,_ = Host_platform.Text.measure mono "WWWW" in
  check "Code font tokens fall back to proportional text"
    (abs_float (narrow -. wide) < 0.1);
  List.iter (Lui_store.apply_op store)
    [ CreateNode (2, Column); CreateNode (3, Column)
    ; RemoveProp (1, FontSize)
    ; SetProp (2, FontSize, StringValue "var(--font-alias, 14px)")
    ; SetProp (3, FontSize, StringValue "12px")
    ; InsertChild (2, 1, 0) ];
  let engine = Text_engine.create ~store:(fun () -> store) ~scale:(fun () -> 1.)
    ~scene:(fun () -> failwith "Text measurement must not require a scene") in
  List.iter (Lui_store.apply_op store)
    [ CreateNode (4, Textarea)
    ; SetProp (4, DataAttrs, StringValue (data_attrs_encode ["data-native-code-editor","true"])) ];
  let source = String.make 3000 'x' ^ "\nemoji 🙂" in
  let region = Lui_scene.rect 0. 0. 500. 100. in
  let paint = Text_engine.input_layout ~display_only:true engine 4 region source in
  let edit = Text_engine.input_layout engine 4 region source in
  check "Inactive code keeps editing geometry without computing every caret"
    (Array.length paint.shaped.lay_lines = 2 &&
     Array.length paint.shaped.lay_breaks = 0 &&
     Array.length edit.shaped.lay_breaks > 3000 &&
     paint.origin_x = edit.origin_x && paint.origin_y = edit.origin_y &&
     Text_engine.measure_text engine 4 source = (edit.shaped.lay_width, edit.shaped.lay_height));
  let height () = snd (Text_engine.measure_text engine 1 "Text") in
  let initial_height = height () in
  Theme_vars.install_snapshot (Yojson.Safe.to_string (`Assoc
    ["mode",`String "light";
     "vars",`Assoc ["--font-alias",`String "32px"; "--font-code",`String "monospace"]]));
  check "Text measurement reused the previous theme's inherited font"
    (height () > initial_height);
  Lui_store.apply_op store (InsertChild (3, 1, 0));
  check "Text measurement reused the previous parent's inherited font"
    (height () < initial_height);
  Theme_vars.install_snapshot (Yojson.Safe.to_string (`Assoc
    ["mode",`String "light";
     "vars",`Assoc (List.map (fun (key,value) -> key,`String value) snapshot.Ui_theme.vars)]));
  print_endline "native theme typography: OK"

let () =
  let store = Lui_store.create () in
  Lui_store.apply_op store (CreateNode (1, Text));
  let text = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789" in
  Lui_store.apply_op store (SetProp (1, TextValue, StringValue text));
  let rect = Lui_scene.rect 100. 200. 180. 200. in
  let ui = Lui_window.Ui.create () in
  let scene = Lui_scene.create
    ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:64 ~h:64)
    ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:64 ~h:64) in
  let engine = Text_engine.create ~scene:(fun () -> scene) ~scale:(fun () -> 2.)
    ~store:(fun () -> store) in
  let env : Host_requests.env =
    { store; ui; rects=Lui_window.Rects.create (); rect_of=(fun _ -> rect);
      scale=(fun () -> 2.); measure=(Text_engine.measure_text engine);
      image_size_of = (fun _ -> None);
      text_flow=(fun _ -> None);text_layout=(fun id s -> Text_engine.text_layout engine id rect s);
      apply_batch=(fun _ -> ()); apply_actions=(fun _ -> ());
      set_ime_rect=(fun _ -> ()); focused_text_input=(fun _ -> ());
      toggle_native_performance = (fun () -> failwith "Unexpected native performance toggle");
      repaint=(fun () -> ()) } in
  let ctx : Host_requests.ed_ctx =
    {sink=2; ox=100.; oy=200.; runs=[|0,String.length text|]; kinds=[|"p"|];nodes=[|1|];
     groups=[|{Host_requests.group_node=1;group_indices=[|0|]}|]} in
  let x,y,h = Host_requests.caret_rect env ctx (String.length text) in
  check "Wrapped caret must be on the final visual line" (y > 0.);
  check "Wrapped caret must fit the run width" (x <= rect.w);
  check "Caret must cover one line" (h > 0. && h < rect.h);
  check "Clicking the wrapped end must return the final byte offset"
    (Host_requests.offset_at env ctx (int_of_float (x +. 1.))
       (int_of_float (y +. h /. 2.)) = String.length text);
  let layout,_,_ = env.text_layout 1 text in
  check "Line ranges must describe every visual line"
    (List.length (String.split_on_char ';' (Host_requests.line_ranges env ctx))
       = Array.length layout.Lui_text.lay_lines);
  let prefix = "alphabet " in
  let edge = String.length prefix in
  List.iter (Lui_store.apply_op store)
    [CreateNode (6, Paragraph); SetProp (6, StyleClass, StringValue "ed-line");
     CreateNode (7, Text); SetProp (7, TextValue, StringValue prefix);
     CreateNode (8, Text); SetProp (8, TextValue, StringValue "code");
     SetProp (8, PaddingHorizontal, IntValue 6);
     InsertChild (6, 7, 0); InsertChild (6, 8, 1)];
  let prefix_width, _ = Text_engine.measure_text engine 7 prefix in
  let narrow = { rect with w = prefix_width +. 2. } in
  let padded = { env with text_flow = (fun id -> Text_engine.flow_surface engine id narrow) } in
  let padded_ctx = { ctx with runs = [|0, edge; edge, edge + 4|];
    kinds = [|"p"; "p"|]; nodes = [|7; 8|];
    groups = [|{Host_requests.group_node = 6; group_indices = [|0; 1|]}|] } in
  let padded_ranges = Host_requests.line_ranges padded padded_ctx in
  check ("Padded text fixture must wrap at the start of the padded run: " ^ padded_ranges)
    (padded_ranges = "0,9;9,13");
  let _, before_y, _ = Host_requests.caret_rect padded padded_ctx (edge - 1) in
  let _, end_y, _ = Host_requests.caret_rect ~upstream:true padded padded_ctx edge in
  check "An upstream caret before a wrapped padded run stays on the preceding row"
    (abs_float (before_y -. end_y) < 0.01);
  if Sys.win32 then begin
    List.iter (Lui_store.apply_op store)
      [CreateNode (9, Text); SetProp (9, TextValue, StringValue "`");
       SetProp (9, DisplayValue, StringValue "none"); InsertChild (6, 9, 1);
       CreateNode (10, Text); SetProp (10, TextValue, StringValue "`");
       SetProp (10, DisplayValue, StringValue "none"); InsertChild (6, 10, 3)];
    let source = prefix ^ "`code`" in
    let ctx = { padded_ctx with
      runs = [|0, edge; edge, edge + 1; edge + 1, edge + 5; edge + 5, edge + 6|];
      kinds = [|"p"; "o"; "p"; "d"|]; nodes = [|7; 9; 8; 10|];
      groups = [|{Host_requests.group_node = 6; group_indices = [|0; 1; 2; 3|]}|]
    } in
    let ranges = Host_requests.line_ranges padded ctx |> String.split_on_char ';'
      |> List.map (fun range -> Scanf.sscanf range "%d,%d" (fun lo hi -> lo, hi)) in
    let model = Edit_model.set_lines (Edit_model.create source) ranges in
    let model = Edit_model.select model ~anchor:2 ~focus:2 in
    let press ?(shift = false) key m =
      Editor_keys.edit_key ~route:Edit_input.no_route ~conduit:Edit_input.no_conduit
        ~repeat:false "wrapped-code" (Edit_model.key_ev ~shift key) m in
    let at_end = press "End" model in
    let selected = press ~shift:true "End" model in
    let at_code = Edit_model.select model ~anchor:(edge + 1) ~focus:(edge + 1) in
    check "End before wrapped code edits before its hidden opening delimiter"
      ((press "Backspace" at_end).source = "alphabet`code`"
       && Edit_model.revealed_delims at_end = []
       && Edit_model.revealed_delims selected = []
       && (Edit_model.insert_text selected "X").source = "alX`code`"
       && List.length (Edit_model.revealed_delims at_code) = 2)
  end;
  (* A fragment layout can include hidden runs whose layout frame is empty. *)
  let source = "**é🧪**" in
  List.iter (Lui_store.apply_op store)
    [CreateNode (3, Text); SetProp (3, TextValue, StringValue "**");
     SetProp (3, DisplayValue, StringValue "none");
     CreateNode (4, Text); SetProp (4, TextValue, StringValue "é🧪");
     CreateNode (5, Text); SetProp (5, TextValue, StringValue "**");
     SetProp (5, DisplayValue, StringValue "none")];
  let fragment_rect id = if id = 4 then rect else Lui_scene.rect 0. 0. 0. 0. in
  let fallback = {env with rect_of=fragment_rect;
    text_layout=(fun id s -> Text_engine.text_layout engine id (fragment_rect id) s)} in
  let fragments = {ctx with runs=[|0,2; 2,8; 8,10|]; kinds=[|"d";"p";"d"|];
    nodes=[|3;4;5|]; groups=[||]} in
  let _,glyph_y,glyph_height = Host_requests.caret_rect fallback fragments 2 in
  let clip = Lui_scene.rect rect.x (rect.y +. glyph_y) rect.w (glyph_height /. 2.) in
  let glyphs = Host_requests.accessibility_bounds fallback fragments ~clip ~caret:2
    |> List.filter_map (fun (first,last,(bounds : Lui_scene.rect)) ->
      if first = last then None else Some (first,last,bounds))
    |> List.sort compare in
  check "AX geometry keeps one visible row and clipped bounds for complete Unicode spans"
    (Host_requests.accessibility_line_starts fallback fragments source = [0]
     && List.map (fun (first,last,_) -> first,last) glyphs = [2,4; 4,8]
     && List.for_all (fun (_,_,(bounds : Lui_scene.rect)) ->
       bounds.y = clip.y && abs_float (bounds.h -. clip.h) < 0.01) glyphs);
  let pending,_,_ = Text_engine.text_layout engine 1 (Lui_scene.rect 0. 0. 0. 0.) text in
  check "Pending layout wraps each character into its own visual line"
    (Array.length pending.Lui_text.lay_lines = 1);
  Lui_store.apply_op store (SetProp (1, WhiteSpace, StringValue "nowrap"));
  let single,_,_ = env.text_layout 1 text in
  check "No-wrap sidebar text became multiple visual lines after resize"
    (Array.length single.Lui_text.lay_lines = 1);
  let _,measured_height = Text_engine.measure_text ~width:rect.w engine 1 text in
  check "No-wrap measurement disagreed with painted text"
    (abs_float (measured_height -. single.lay_height *. 2.) < 0.01);
  Lui_store.apply_op store (SetProp (1, TextOverflow, StringValue "ellipsis"));
  scene.glyphs <- [];
  ignore (Text_engine.text_ops engine 1 rect (Lui_scene.color 0 0 0 255) text);
  check "Ellipsized sidebar text escaped its resized bounds"
    (scene.glyphs <> [] && List.for_all (fun g ->
       g.Lui_scene.gbox.gx +. g.gbox.gw <= rect.x +. rect.w +. 2.) scene.glyphs);
  Lui_store.apply_op store (CreateNode (10000,Column));
  for index=0 to 999 do
    let id = 10001 + index in
    List.iter (Lui_store.apply_op store)
      [CreateNode (id,Text); InsertChild (10000,id,index)]
  done;
  let previous_focus = !Host_requests.editor_focus_bid in
  Host_requests.editor_focus_bid := None;
  let before = Gc.allocated_bytes () in
  for _=1 to 100 do Host_requests.ensure_ed_focus_ env done;
  let focus_bytes = (Gc.allocated_bytes () -. before) /. 100. in
  Printf.printf "native unfocused editor recovery allocated %.0f bytes/poll\n%!" focus_bytes;
  check "Unfocused idle polls allocate a complete node list"
    (focus_bytes <= 1024.);
  check "Idle recovery must not focus a non-editor node" (Lui_window.Ui.focused ui = 0);
  Host_requests.editor_focus_bid := previous_focus;
  Lui_store.apply_op store (DropNode 10000);
  List.iter (Lui_store.apply_op store)
    [CreateNode (10, Column); CreateExtension (20, "logseq-editor", "test");
     InsertChild (10,20,0); SetExtensionProp (20,"block-id",StringValue "block")];
  Lui_window.Ui.set_focused ui store 20;
  List.iter (Lui_store.apply_op store)
    [DropNode 20; CreateExtension (21,"logseq-editor","test");
     InsertChild (10,21,0); SetExtensionProp (21,"block-id",StringValue "block")];
  Host_requests.ensure_ed_focus_ env;
  check "Remounted editor must own the next input before frame cleanup"
    (Lui_window.Ui.focused ui = 21);
  for id=1000 to 2000 do Lui_store.apply_op store (CreateNode (id,Column)) done;
  ignore (Host_requests.ed_ctx env "block");
  let before = (Gc.quick_stat ()).Gc.minor_words in
  for _=1 to 100 do ignore (Host_requests.ed_ctx env "block") done;
  check "Idle caret lookups must not walk and allocate the entire store"
    ((Gc.quick_stat ()).Gc.minor_words -. before < 10000.);
  let moved_env = {env with rect_of=(fun _ -> Lui_scene.rect 120. 260. 180. 200.)} in
  (match Host_requests.ed_ctx moved_env "block" with
   | Some ctx -> check "Cached editor context must follow scroll geometry" (ctx.ox=120. && ctx.oy=260.)
   | None -> failwith "Editor context disappeared");
  let old_env = !Host_requests.env and old_pending = !Editor_state.pending_focus in
  let request = Editor_actions.make_focus_request ~click:(0., 125., 205.) "block" 10 in
  Fun.protect ~finally:(fun () ->
      Host_requests.env := old_env; Editor_state.pending_focus := old_pending) (fun () ->
    Host_requests.env := Some env;
    Lui_store.apply_op store (SetExtensionProp (21,"caret",IntValue 10));
    Editor_state.pending_focus := Some request;
    check "An unresolved initial click must not paint the temporary end caret"
      (Host_requests.editor_caret_key ()=None
       && Host_requests.editor_overlay_ops ~ime:Lui_ime.initial ~color:(Lui_scene.color 0 0 0 255)=[]);
    request.Editor_state.focus_click <- None;
    check "Resolving the initial click must restore the native caret"
      (Host_requests.editor_caret_key ()=Some ("block",10)));
  List.iter (Lui_store.apply_op store)
    [CreateNode (30, Scroll); CreateNode (31, Scroll); CreateNode (32, Column);
     CreateNode (33, Row); CreateExtension (34, "logseq-editor", "caret-scroll");
     CreateNode (35, Text); SetProp (33, StyleClass, StringValue "ed-line");
     SetProp (35, StyleClass, StringValue "ed-r"); SetProp (35, TextValue, StringValue "a");
     InsertChild (30,31,0); InsertChild (31,32,0); InsertChild (32,34,0);
     InsertChild (32,33,1); InsertChild (33,35,0);
     SetExtensionProp (34,"block-id",StringValue "caret-scroll");
     SetExtensionProp (34,"runs",StringValue "0,1,p");
     SetExtensionProp (34,"caret",IntValue 0)];
  Lui_window.Ui.set_focused ui store 34;
  let outer = Lui_scene.rect 0. 80. 400. 500.
  and inner = Lui_scene.rect 0. 60. 400. 300. in
  let shift = ref 0. in
  let rect_of = function
    | 30 -> outer
    | 31 -> inner
    | _ -> {rect with y = rect.y -. !shift}
  in
  let color = Lui_scene.color 0 0 0 255 in
  let old_env = !Host_requests.env in
  Fun.protect ~finally:(fun () -> Host_requests.env := old_env) (fun () ->
    Host_requests.install {env with rect_of;
      text_layout=(fun id text -> Text_engine.text_layout engine id (rect_of id) text)};
    match Host_requests.editor_overlay_ops ~ime:Lui_ime.initial ~color with
    | [Lui_scene.Fill {frect=visible; _}] ->
      shift := visible.y -. outer.y +. visible.h /. 2.;
      let clipped = {visible with y=outer.y; h=visible.h /. 2.} in
      check "The native caret must stop at the outer scroll edge"
        (match Host_requests.editor_overlay_ops ~ime:Lui_ime.initial ~color with
         | [Lui_scene.Fill {frect=r; _}] ->
           r.x = clipped.x && r.y = clipped.y && r.w = clipped.w
           && abs_float (r.h -. clipped.h) < 0.01
         | _ -> false);
      shift := visible.y -. (inner.y +. inner.h +. 1.);
      check "The native caret must not paint below the inner scroll edge"
        (Host_requests.editor_overlay_ops ~ime:Lui_ime.initial ~color = [])
    | _ -> failwith "Expected one visible native caret");
  print_endline "native editor wrapped geometry, initial click and scroll clipping: OK"

let () =
  let store = Lui_store.create () and ui = Lui_window.Ui.create () in
  let rects = Lui_window.Rects.create () in
  List.iter (Lui_store.apply_op store)
    [
      CreateNode (1, Scroll);
      CreateNode (2, Column);
      CreateExtension (3, "logseq-editor", "focus-scroll");
      InsertChild (1, 2, 0);
      InsertChild (2, 3, 0);
      SetExtensionProp (3, "block-id", StringValue "focus-scroll");
    ];
  Hashtbl.replace rects 1 (Lui_scene.rect 0. 0. 800. 600.);
  Lui_window.Ui.set_content_rect ui (Lui_window.Rects.get rects);
  Lui_window.Ui.set_scroll_cap ui 1 400.;
  let metric_toggles = ref 0 in
  let env : Host_requests.env =
    {
      store;
      ui;
      rects;
      rect_of = Lui_window.Rects.get rects;
      scale = (fun () -> 1.);
      measure = (fun _ _ -> (0., 0.));
      image_size_of = (fun _ -> None);
      text_flow=(fun _ -> None);text_layout = (fun _ _ -> failwith "Unexpected text layout");
      apply_batch = (fun _ -> ());
      apply_actions = (fun _ -> ());
      set_ime_rect = (fun _ -> ());
      focused_text_input = (fun _ -> ());
      toggle_native_performance = (fun () -> incr metric_toggles);
      repaint = (fun () -> ());
    }
  in
  let old_env = !Host_requests.env
  and old_focus = !Host_requests.editor_focus_bid
  and old_pending = !Host_requests.pending_focus
  and old_reveal = !Host_requests.pending_focus_reveal in
  Fun.protect
    ~finally:(fun () ->
      ignore (Host_requests.try_set_input_focus env "focus-scroll" false);
      Host_requests.env := old_env;
      Host_requests.editor_focus_bid := old_focus;
      Host_requests.pending_focus := old_pending;
      Host_requests.pending_focus_reveal := old_reveal)
    (fun () ->
      Host_requests.env := Some env;
      Host_requests.handle "native-performance-toggle\n{}";
      check "Native metrics request must reach its installed toggle callback" (!metric_toggles=1);
      Host_requests.editor_focus_bid := None;
      Host_requests.pending_focus := [];
      check "The mounted editor did not accept focus"
        (Host_requests.try_set_input_focus env "focus-scroll" true);
      Host_requests.flush_pending_focus ();
      check "Focus scrolled using an unmeasured editor rectangle"
        (Lui_window.Ui.scroll_offset ui 1 = 0.);
      Hashtbl.replace rects 2 (Lui_scene.rect 0. 900. 800. 40.);
      Lui_window.Ui.notify_layout ui;
      Host_requests.flush_pending_focus ();
      check
        "A newly focused editor below the viewport was not revealed after \
         layout"
        (Lui_window.Ui.scroll_offset ui 1 = 340.);
      ignore (Lui_window.Ui.scroll_to ui store 1 0.);
      Host_requests.flush_pending_focus ();
      check "Idle focus recovery undid a manual scroll"
        (Lui_window.Ui.scroll_offset ui 1 = 0.);
      ignore (Host_requests.try_set_input_focus env "focus-scroll" true);
      ignore (Host_requests.try_set_input_focus env "focus-scroll" false);
      Lui_store.apply_op store (DropNode 3);
      Host_requests.flush_pending_focus ();
      check "A blurred editor retained a pending scroll request"
        (Lui_window.Ui.scroll_offset ui 1 = 0.));
  print_endline "native deferred focus reveal: OK"

(* Each fixture mounts independent application schedulers. Editor projections
   must borrow state from that fixture, rather than a previously disposed app. *)
let reset_view_state () =
  Editor_state.st := None;
  Editor_state.field_sigs_opt := None;
  Settings_state.st := None;
  (* lazily-created chrome state memoizes per process and binds the first
     mounting instance's scheduler — a full page view in a fresh fixture
     would mix schedulers in the selection bar's reactive inputs *)
  Popups_state.active := None;
  Cmdk_state.latest_vs := None;
  Cmdk_state.latest_t := None;
  Properties_dialog.current_sig := None;
  Properties_dialog.current := None

let with_test_entry run =
  Native_embed.with_entry_lock (fun () ->
    let previous = !Editor_state.st and fields = !Editor_state.field_sigs_opt
    and preferences = !Settings_state.st in
    reset_view_state ();
    Fun.protect ~finally:(fun () ->
      Editor_state.st := previous; Editor_state.field_sigs_opt := fields;
      Settings_state.st := preferences) run)

let () = with_test_entry (fun () ->
  let graphs_dir = Filename.temp_dir "logseq-auto-backup-" "" in
  let rec cleanup path =
    if (Unix.lstat path).st_kind = Unix.S_DIR then (
      Array.iter (fun name -> cleanup (Filename.concat path name)) (Sys.readdir path);
      Unix.rmdir path)
    else Unix.unlink path in
  Fun.protect ~finally:(fun () -> cleanup graphs_dir) (fun () ->
    let repo = "logseq_db_.Demo" in
    let graph = Filename.concat graphs_dir (Daemon_client.encode_graph repo) in
    Unix.mkdir graph 0o700;
    let root = Filename.concat graph "backup" in
    Unix.mkdir root 0o700;
    let manual = Filename.concat root "manual" in
    Unix.mkdir manual 0o700;
    let write path = Out_channel.with_open_bin path (fun out -> output_string out "fixture") in
    write (Native_backup.db manual);
    write (Native_backup.metadata manual);
    let time i = 1_700_000_000_000 + i * Native_backup.hour_ms in
    let delayed = ref None in
    let run_at now snapshot = Native_backup.run ~graphs_dir ~repo ~now ~snapshot
        ~defer:(fun delay -> delayed := Some delay) in
    let run i = run_at (time i) in
    let finish promise =
      Host.drain ();
      match promise.Js.Promise.state with
      | Js.Promise.Resolved () -> ()
      | Js.Promise.Rejected error -> raise error
      | Js.Promise.Pending -> failwith "Unsettled backup" in
    let failed = run 0 (fun path -> write path; Js.Promise.reject Exit) in
    check "A failed backup propagates the error and cleans staging files"
      ((try finish failed; false with Exit -> true) && Array.length (Sys.readdir root) = 2);
    let pending, resolve, _ = Js.Promise.pending () in
    let first = run 0 (fun path -> write path; pending) in
    Host.drain ();
    let unexpected _ = failwith "Duplicate snapshot" in
    finish (run 0 unexpected);
    check "Incomplete backups stay invisible" (Native_backup.entries root repo = []);
    resolve (); finish first;
    finish (run_at (time 1 - 1000) unexpected);
    check "Reopening keeps the original hourly deadline" (!delayed = Some 1000);
    for i = 1 to Native_backup.keep do
      finish (run i (fun path -> write path; Js.Promise.resolve ()))
    done;
    check "Rotation retains the newest automatic snapshots and preserves manual backups"
      (List.map fst (Native_backup.entries root repo) =
       List.init Native_backup.keep (fun i -> time (Native_backup.keep - i))
       && Sys.file_exists (Native_backup.db manual))))

let () =
  with_test_entry (fun () ->
    let store = Lui_store.create () in
    let backend =
      { backend_profile = profile MacOS GenericHost
      ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) }
    in
    let registry = Lui_extension.registry () in
    Logseq_el.register_all registry;
    Logseq_katex.register registry;
    Logseq_codemirror.register registry;
    Logseq_editor.register registry;
    let uuid = "10000000-0000-4000-8000-000000000014" in
    let title = "Reading notes" in
    let block = { (Model.empty_block ~uuid ~title ~is_page:false) with
      block_asset_type = Some "pdf"; block_asset_url = Some "file:///docs/source.pdf" } in
    let previous = !Pdf_assets.current_asset_state in
    Pdf_assets.current_asset_state := None;
    let app = Lui_app.create_with_extensions backend registry () (fun () () -> ())
        (fun _ _ _ -> Asset_dom.content_view uuid block) in
    Fun.protect ~finally:(fun () ->
      ignore (Lui_app.dispose app);
      Pdf_assets.current_asset_state := previous) (fun () ->
      ignore (Lui_app.start app);
      ignore (Lui_app.flush app);
      let labels = List.filter_map (fun id -> Lui_store.string_prop store id "text")
          (Lui_store.preorder store) in
      check "PDF asset renders the block title once" (labels = [title])))

let test_media_keyboard_focus ?(audio_webm = false) ~source ~extension ~remote () =
  with_test_entry (fun () ->
    let store = Lui_store.create () in
    let backend =
      { backend_profile = profile MacOS GenericHost
      ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) }
    in
    let registry = Lui_extension.registry () in
    Logseq_el.register_all registry;
    Logseq_katex.register registry;
    Logseq_codemirror.register registry;
    Logseq_editor.register registry;
    let uuid = "10000000-0000-4000-8000-000000000013" in
    let filename = (if audio_webm then "Audio-voice" else uuid) ^ "." ^ extension in
    let block = { (Model.empty_block ~uuid ~title:filename ~is_page:false) with
      block_asset_type = Some extension; block_asset_url = Some source }
    in
    let previous_overlays = !Properties_state.view_overlays_state in
    Properties_state.view_overlays_state := None;
    let app =
      Lui_app.create_with_extensions backend registry false (fun _ () -> true)
        (fun _ rebuilt _ ->
          let button text = Lui_elements.button ~text ~on_press:ignore [] in
          let overlays = Lui_elements.scoped (fun context ->
            Lui_elements.column
              [ reactive
                  (fun items -> Lui_elements.column
                    (List.map (fun overlay -> overlay.Properties_state.vo_view) items))
                  (Properties_state.view_overlays context) ])
          in
          reactive
            (fun rebuilt -> Lui_elements.column
              [ button "Before"; Asset_dom.content_view uuid block
              ; button (if rebuilt then "After rebuild" else "After")
              ; overlays ])
            rebuilt)
    in
    let previous_control = !Asset_dom.on_native_media_control in
    let previous_failed = !Asset_dom.local_media_failed in
    Fun.protect ~finally:(fun () ->
      Asset_dom.on_native_media_control := previous_control;
      Asset_dom.local_media_failed := previous_failed;
      Properties_state.view_overlays_state := previous_overlays;
      ignore (Lui_app.dispose app)) (fun () ->
      ignore (Lui_app.start app);
      ignore (Lui_app.flush app);
      let find key value =
        List.find (fun id -> Lui_store.string_prop store id key = Some value)
          (Lui_store.preorder store)
      in
      let media = find "src" source in
      if audio_webm then
        check "A WebM recording must use the audio player"
          (Lui_store.kind store media = "extension:logseq-audio");
      let before = find "text" "Before" and after = find "text" "After" in
      let ui = Lui_window.Ui.create () in
      let focusables () =
        Lui_focus.focusables ~hidden:(Lui_window.Ui.hidden ui store) store ~scope:None
      in
      let webkit_mute = remote || extension = "mp3" || audio_webm in
      let transport, last =
        match focusables () with
        | [first; transport; mute; last] when first = before && webkit_mute ->
          check "Tab must reach the WebKit mute control after the transport"
            (Lui_store.string_prop store mute "accessibility-label" = Some (I18n.t "asset/mute"));
          transport, last
        | _ when webkit_mute ->
          failwith "Tab skipped the WebKit mute control"
        | [first; transport; _mute; volume; speed; fullscreen; last]
            when first = before && not remote && extension = "mp4" ->
          check "Tab must reach the native video volume slider"
            (Lui_store.kind store volume = "slider"
             && Lui_store.string_prop store volume "accessibility-label"
                = Some (I18n.t "asset/video-volume"));
          check "Tab must reach the native playback speed control"
            (Lui_store.string_prop store speed "accessibility-label"
             = Some (I18n.t "asset/playback-speed"));
          check "Tab must reach the native fullscreen control after playback speed"
            (Lui_store.string_prop store fullscreen "accessibility-label"
             = Some (I18n.t "asset/enter-fullscreen"));
          transport, last
        | [first; transport; last] when first = before && extension = "webm" ->
          transport, last
        | _ -> failwith ("Tab skipped the player for " ^ source)
      in
      check "Tab must reach the media transport before the next control"
        (Lui_store.string_prop store transport "accessibility-label" = Some filename
         && last = after);
      if audio_webm then
        check "A WebM recording must use the WebKit keyboard transport"
          (Host_webviews.is_media_keyboard_transport store transport);
      let activated = ref None in
      Asset_dom.on_native_media_control := (fun id action -> activated := Some (id, action));
      ignore (Lui_app.dispatch_event app (Press transport));
      ignore (Lui_app.flush app);
      check "Activating the transport must toggle playback"
        (!activated = Some (media, `Toggle));
      if not remote && extension = "mp4" then begin
        let fullscreen = find "accessibility-label" (I18n.t "asset/enter-fullscreen") in
        ignore (Lui_app.dispatch_event app (Press fullscreen));
        ignore (Lui_app.flush app);
        check "Activating fullscreen must present the existing media"
          (List.exists (fun id -> Lui_store.int_prop store id "presentation-source-id" = Some media)
             (Lui_store.preorder store));
        Asset_dom.close_video_fullscreen ();
        ignore (Lui_app.flush app);
        check "The local MP4 must accept a playback fallback"
          (Asset_dom.activate_video_fallback media source);
        ignore (Lui_app.flush app);
        check "Switching playback backends must keep the local MP4 keyboard stop"
          (focusables () = [before; transport; after])
      end;
      if not remote then begin
        Asset_dom.notify_local_media_failure media source;
        ignore (Lui_app.flush app);
        check "Tab must skip the controls after local media fails to open"
          (focusables () = [before; after]);
        Asset_dom.local_media_failed := (fun id checked_source ->
          id = media && checked_source = source);
        ignore (Lui_app.send app ());
        ignore (Lui_app.flush app);
        check "The rebuilt view must retain the failed player and skip its controls"
          (find "src" source = media
           && focusables () = [find "text" "Before"; find "text" "After rebuild"])
      end;
      Printf.printf "native %s %s keyboard focus: OK\n%!"
        (if remote then "remote" else "local")
        (if audio_webm then "audio WebM" else extension)))

let () =
  if Platform.is_mac () then begin
    List.iter (fun extension ->
      test_media_keyboard_focus ~remote:false ~extension
        ~source:("file:///media/local-video." ^ extension) ()) ["mp4"; "webm"];
    test_media_keyboard_focus ~audio_webm:true ~remote:false ~extension:"webm"
      ~source:"file:///media/local-recording.webm" ();
    test_media_keyboard_focus ~audio_webm:true ~remote:true ~extension:"webm"
      ~source:"http://example.test/recording?id=42" ();
    test_media_keyboard_focus ~remote:true ~extension:"mp4"
      ~source:"http://example.test/remote-video.mp4" ();
    test_media_keyboard_focus ~remote:true ~extension:"mp3"
      ~source:"https://example.test/remote-audio.mp3" ()
  end

let () =
  if Platform.is_mac () then begin
    let resource = "example.test:8080/some%20file.mp4?sig=%2b%2F%3D#t=2" in
    List.iter (fun (source, expected) ->
      check ("macOS media playback source for " ^ String.escaped source)
        (Asset_dom.media_playback_source source = expected))
      [ ("http:/" ^ resource, "http://" ^ resource)
      ; ("http:\t//" ^ resource, "http://" ^ resource)
      ; (" HTTPS://" ^ resource ^ " ", "https://" ^ resource)
      ; ("file:///tmp/local%20video.mp4", "file:///tmp/local%20video.mp4")
      ; ("note:shared.mp4", "note:shared.mp4")
      ];
    print_endline "native HTTP media playback sources: OK"
  end

let test_published_url_refresh () =
  let module W = Wire in
  let previous_worker = !Runtime.worker and previous_read = !Runtime.read_model
  and previous_flush = !Runtime.app_flush and previous_source = !Runtime.model_source in
  let make_page uuid =
    Option.get (Decode.page_of_summary
      (W.Map [ W.Keyword "block/uuid", W.Uuid uuid
             ; W.Keyword "block/title", W.String uuid ]))
  in
  let first = "10000000-0000-4000-8000-000000000011"
  and target = "10000000-0000-4000-8000-000000000012" in
  let url = "https://publish.example/s/new-page" in
  let published = ref false and departed_fetched = ref false in
  let model uuid =
    { Model.initial with phase = Ready; repo = Some "publish-refresh-test"
    ; route = Page uuid; route_page = Some (make_page uuid) }
  in
  let store = Lui_store.create () in
  let backend =
    { backend_profile = profile MacOS GenericHost
    ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) }
  in
  let registry = Lui_extension.registry () in
  Logseq_el.register_all registry;
  Logseq_katex.register registry;
  Logseq_codemirror.register registry;
  Logseq_editor.register registry;
  Fun.protect ~finally:(fun () ->
    Runtime.worker := previous_worker;
    Runtime.read_model := previous_read;
    Runtime.app_flush := previous_flush;
    Runtime.model_source := previous_source) (fun () ->
    Runtime.read_model := (fun () -> model first);
    Runtime.worker := Some
      { Worker_client.invoke_fn = (fun name args ->
          let rows =
            match name, args with
            | "thread-api/get-display-properties", [_; request]
              when !published &&
                W.get request "block" = Some (Properties_data.uuid_ref first) ->
                departed_fetched := true;
                []
            | "thread-api/get-display-properties", [_; request]
              when !published &&
                W.get request "block" = Some (Properties_data.uuid_ref target) ->
                [ W.Map
                    [ W.Keyword "property-id", W.Keyword Publish_view.published_url_ident
                    ; W.Keyword "property", W.Map
                        [ W.Keyword "db/id", W.Int 1
                        ; W.Keyword "db/ident", W.Keyword Publish_view.published_url_ident
                        ; W.Keyword "block/title", W.String "Published URL"
                        ; W.Keyword "logseq.property/type", W.Keyword "url" ]
                    ; W.Keyword "value", W.String url ] ]
            | _ -> []
          in
          Js.Promise.resolve (W.Map [W.Keyword "full-properties", W.List rows]))
      ; on_message = (fun _ _ -> ())
      ; dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
    let app = Lui_app.create_with_extensions backend registry (model first)
        (fun _ next -> next) (fun _ models _ ->
          Runtime.model_source := Some models;
          Page.region models) in
    Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
      Runtime.read_model := (fun () -> Lui_app.model app);
      Runtime.app_flush := (fun () -> ignore (Lui_app.flush app));
      let has_url () = Lui_store.preorder store |> List.exists (fun id ->
        List.exists (fun prop -> Lui_store.string_prop store id prop = Some url)
          ["text"; "url"; "href"]) in
      let flush () = Host.drain (); ignore (Lui_app.flush app); Host.drain () in
      ignore (Lui_app.start app);
      flush ();
      ignore (Lui_app.send app (model target));
      flush ();
      check "An empty page starts without a published URL" (not (has_url ()));
      published := true;
      ignore (Properties_state.refresh_all_now ());
      flush ();
      check "A published URL appears on the current page without revisiting"
        (has_url ());
      check "Property refresh skips the departed page" (not !departed_fetched)))

let () = with_test_entry (fun () ->
  let previous = !Platform.host_request and requests = ref [] in
  Fun.protect ~finally:(fun () -> Platform.host_request := previous) (fun () ->
    Platform.host_request := (fun request -> requests := request :: !requests);
    let result = ref None in
    let account = Printf.sprintf "absent-%d-%.0f" (Unix.getpid ()) (Unix.gettimeofday () *. 1e6) in
    ignore (Js.Promise.catch (fun error -> result := Some (Error error); Js.Promise.resolve ())
      (Js.Promise.then_ (fun value -> result := Some (Ok value); Js.Promise.resolve ())
        (Platform.secret_operation ~operation:"get" ~service:"Logseq Native Regression"
          ~account:(account ^ "-中文") ~interactive:false ())));
    check "Credential lookup must issue exactly one host request" (List.length !requests = 1);
    Host_requests.handle (List.hd !requests);
    Host.drain ();
    check "Credential replies must release their pending request" (Hashtbl.length Platform.keychain_pending = 0);
    check "Absent credentials must resolve"
      (!result = Some (Ok None)));
  print_endline "native keychain completion and Unicode account: OK")

let () = with_test_entry (fun () ->
  let previous = !Platform.host_request and requests = ref [] in
  let tokens_before = !Platform.auth_tokens and managed_before = !Platform.auth_managed in
  Fun.protect ~finally:(fun () ->
      Platform.host_request := previous;
      Platform.auth_tokens := tokens_before;
      Platform.auth_managed := managed_before;
      Platform.saved_auth_recovery := None) (fun () ->
    Platform.host_request := (fun request -> requests := request :: !requests);
    let observe promise =
      let result = ref None in
      ignore (Js.Promise.then_ (fun value -> result := Some value; Js.Promise.resolve ()) promise);
      result in
    let first_auth_account =
      if Sys.win32 then "logseq-auth:id-token" else "logseq-auth" in
    let reply ~interactive ~status ?value ?(account=first_auth_account) () =
      let fields = match !requests with
        | [request] -> (match String.split_on_char '\n' request with
            | ["keychain"; payload] -> Yojson.Safe.from_string payload
            | _ -> failwith "Expected a keychain request")
        | _ -> failwith "Expected exactly one auth restore keychain request" in
      requests := [];
      let member key = Yojson.Safe.Util.member key fields in
      check "Saved sign-in recovery reads the expected credential item"
        (member "operation" = `String "get"
         && member "interactive" = `Bool interactive
         && member "service" = `String "Logseq"
         && member "account" = `String account);
      Platform.note_keychain_result (`Assoc
        (["request-id", member "request-id"; "status", `String status]
         @ Option.to_list (Option.map (fun value -> "value", `String value) value)));
      Host.drain () in
    let reply_record ~interactive record =
      if Sys.win32 then
        let tokens = Platform.parse_auth_record record in
        List.iter (fun key ->
          reply ~interactive ~status:"ok" ~account:("logseq-auth:" ^ key)
            ~value:(List.assoc key tokens) ())
          ["id-token"; "access-token"; "refresh-token"]
      else reply ~interactive ~status:"ok" ~value:record () in
    let result = observe (Platform.restore_auth ()) in
    reply ~interactive:false ~status:"error" ();
    check "An unrelated Keychain error remains a startup failure"
      (!result = Some (Error ()) && not (Platform.has_saved_auth_recovery ()) && !requests = []);
    let record =
      {|{"id-token":"fixture-id","access-token":"fixture-access","refresh-token":"fixture-refresh"}|} in
    List.iter (fun (status, value, allowed) ->
      Platform.auth_tokens := [];
      let result = observe (Platform.restore_auth ()) in
      reply ~interactive:false ~status:"access-required" ();
      check "Startup defers Keychain access to Login without changing auth"
        (!result = Some (Ok ()) && Platform.has_saved_auth_recovery ()
         && !requests = [] && !Platform.auth_tokens = []);
      let restored = observe (Platform.restore_saved_auth ()) in
      (match status, value with
       | "ok", Some record -> reply_record ~interactive:true record
       | _ -> reply ~interactive:true ~status ?value ());
      let reopened = observe (Platform.restore_saved_auth ()) in
      Host.drain ();
      check "The original credential is restored on approval and Login never retries"
        (!restored = Some (Ok allowed) && !reopened = Some (Ok false)
         && !requests = [] && not (Platform.has_saved_auth_recovery ())
         && !Platform.auth_tokens = (if allowed then Platform.parse_auth_record record else [])))
      ["access-cancelled", None, false; "ok", Some record, true]);
  print_endline "native keychain saved sign-in recovery: OK")

let () =
  List.iter (fun source ->
    let directory = Filename.temp_dir "logseq-legacy-auth-test-" "" in
    let ui_dir = Filename.concat directory "ui" in
    let cli_dir = Filename.concat directory "logseq" in
    let state_file = Filename.concat ui_dir "ui-state.json" in
    let legacy_file = match source with
      | "ui" -> state_file
      | _ -> Filename.concat cli_dir "auth.json" in
    let rec remove_tree path =
      if Sys.is_directory path then begin
        Array.iter (fun name -> remove_tree (Filename.concat path name)) (Sys.readdir path);
        Unix.rmdir path
      end else Sys.remove path in
    Fun.protect ~finally:(fun () -> remove_tree directory) (fun () ->
      Unix.mkdir ui_dir 0o700;
      Unix.mkdir cli_dir 0o700;
      Out_channel.with_open_bin legacy_file (fun out ->
        Out_channel.output_string out legacy_auth_fixture);
      let home_key = if Sys.win32 then "USERPROFILE" else "HOME" in
      let env = Unix.environment () |> Array.to_list
        |> List.filter (fun entry ->
            not (String.starts_with ~prefix:(home_key ^ "=") entry
                 || String.starts_with ~prefix:"LOGSEQ_UI_STATE_DIR=" entry)) in
      let env = Array.of_list ((home_key ^ "=" ^ directory)
        :: ("LOGSEQ_UI_STATE_DIR=" ^ ui_dir) :: env) in
      let run phase =
        let exe = Sys.executable_name in
        let pid = Unix.create_process_env exe [|exe; "--legacy-auth-test"; phase|] env
            Unix.stdin Unix.stdout Unix.stderr in
        check ("Legacy " ^ source ^ " auth fixture failed at " ^ phase)
          (snd (Unix.waitpid [] pid) = Unix.WEXITED 0) in
      run "edit";
      check "Preference edits must preserve the original legacy credential file"
        (In_channel.with_open_bin legacy_file In_channel.input_all = legacy_auth_fixture);
      run "recover";
      run "migrated";
      let stored = Yojson.Safe.from_file state_file in
      check "The migrated UI state must persist preferences without plaintext auth"
        (Yojson.Safe.Util.member "theme" stored = `String "dark"
         && Yojson.Safe.Util.member "id-token" stored = `Null)))
    ["ui"; "cli"];
  print_endline "native deferred sign-in and preferences survive restart: OK"

let test_display_math () =
  let with_title_layout ?(wrap_prose = false) ?(inline_flow = false)
      ?(render = fun source -> Render.content source) source inspect =
    let store = Lui_store.create () in
    let backend =
      { backend_profile = profile MacOS GenericHost
      ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) }
    in
    let registry = Lui_extension.registry () in
    Logseq_el.register_all registry;
    Logseq_katex.register registry;
    Logseq_codemirror.register registry;
    Logseq_editor.register registry;
    let app = Lui_app.create_with_extensions backend registry Model.initial
      (fun model () -> model)
      (fun _ _ _ -> Lui_elements.column [ render source ])
    in
    Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
      ignore (Lui_app.start app);
      ignore (Lui_app.flush app);
      let layout = Lui_layout.create () in
      let engine = Text_engine.create ~store:(fun () -> store) ~scale:(fun () -> 1.)
        ~scene:(fun () -> failwith "Text measurement must not require a scene") in
      let measure =
        if wrap_prose || inline_flow then
          fun id text width _ ->
            Some (Text_engine.measure_text ~width:(Host_interaction.measure_width width)
              engine id text)
        else fun _ text _ _ -> Some (float_of_int (String.length text) *. 8., 24.)
      in
      let text_flow = if inline_flow then Some (Text_engine.text_flow engine) else None in
      Lui_layout.sync ~width:600. ~height:300. ~measure ?text_flow layout store;
      let find prop matches =
        List.find (fun id ->
          match Lui_store.string_prop store id prop with
          | Some value -> matches value
          | None -> false) (Lui_store.preorder store)
      in
      let rect id = Option.get (Lui_layout.rect layout id) in
      let math = rect (find "url" (String.starts_with ~prefix:"logseq-math:")) in
      inspect store find rect math)
  in
  with_title_layout "before <mark>$$x^2$$</mark> after"
    (fun store find _ _ ->
      let formula = find "url" (String.starts_with ~prefix:"logseq-math:") in
      check "Native display math retains its HTML highlight"
        (Text_engine.inherited_str store formula "background"
         = Some "var(--ls-page-mark-bg-color,#fef3ac)"));
  let measure_title ?(check_emphasis = false) source =
    with_title_layout source (fun store find rect math ->
      let text content =
        let id = find "text" (fun value -> String.trim value = content) in
        if check_emphasis then
          check ("Surrounding text should retain bold, italic and underline: " ^ content)
            (Text_engine.inherited_weight store id = Some 700
             && Text_engine.inherited_str store id "font-style" = Some "italic"
             && Text_engine.inherited_str store id "text-decoration" = Some "underline");
        rect id
      in
      text "before", math, text "after")
  in
  List.iter (fun (source, check_emphasis, fit_text) ->
    let before, math, after = measure_title ~check_emphasis source in
    let center =
      if fit_text then before.x +. max before.w after.w /. 2.
      else 300.
    in
    check ("Display math should center between the surrounding text lines: " ^ source)
      (before.y +. before.h <= math.y && math.y +. math.h <= after.y
       && Float.abs (math.x +. math.w /. 2. -. center) < 1.))
    [ "before $$x^2$$ after", false, true
    ; "<mark>before $$x^2$$ after</mark>", false, true
    ; "before\n$$x^2$$\nafter", false, true
    ; "before $$x^2$$ after {{youtube M7lc1UVf-VE}}", false, false
    ; "**_<u>before $$x^2$$ after</u>_**", true, true ];
  with_title_layout "$$x^2$$" (fun _ _ _ math ->
    check "A formula-only title should center across the outline"
      (Float.abs (math.x +. math.w /. 2. -. 300.) < 1.));
  let macro = "{{function UNRESOLVED}}" in
  with_title_layout (macro ^ "$$x^2$$") (fun _ find rect math ->
    let content = rect (find "text" (( = ) macro)) in
    check "Display math beside a literal function macro should center on the title content"
      (Float.abs (math.x +. math.w /. 2. -. (content.x +. content.w /. 2.)) < 1.));
  let prose = String.concat " " (List.init 16 (fun _ -> "Wrapping text with spaces")) in
  with_title_layout ~wrap_prose:true ("**" ^ prose ^ " $$x^2$$ after**")
    (fun _ find rect math ->
      let before = rect (find "text" (String.starts_with ~prefix:prose)) in
      let after = rect (find "text" (fun value -> String.trim value = "after")) in
      check "A display formula should center across the outline when prose wraps"
        (before.h > after.h && Float.abs (math.x +. math.w /. 2. -. 300.) < 1.));
  let before, math, after = measure_title "**before $x^2$ after**" in
  check "Inline math inside emphasis should preserve the surrounding inline text"
    (before.x +. before.w <= math.x && math.x +. math.w <= after.x
     && before.w >= 47. && after.w >= 47.);
  let render_link formula =
    let open Lui_elements in
    Logseq_el.el ~tag:"span" ~style_class:"block-title-wrap"
      [ Logseq_el.el ~tag:"span" ~style_class:"page-reference"
          [ row [ link ~url:"#"
              [ row ~display:`contents
                  [ text ~value:"before " []
                  ; Render_inline.katex_el ~block:false ~display:false formula
                  ; text ~value:" after" [] ] ] ] ] ] in
  with_title_layout ~inline_flow:true ~render:render_link "1+1=2" (fun _ find rect math ->
    let before = rect (find "text" (fun value -> String.trim value = "before")) in
    let center (r : Lui_scene.rect) = r.y +. r.h /. 2. in
    check "Inline math inside a block reference should center on the surrounding text"
      (Float.abs (center before -. center math) <= 1.))

let check_pdf_page_shortcuts () =
  let module Pdf = Host_pdf_viewer in
  let module Input = Lui_window.Input in
  let store = Lui_store.create () and ui = Lui_window.Ui.create () in
  let id = 2 and dialog = 3 and table = 4 in
  List.iter (Lui_store.apply_op store)
    [ CreateNode (1, Column)
    ; CreateExtension (id, "logseq-pdf", "")
    ; InsertChild (1, id, 0)
    ; CreateNode (table, Scroll)
    ; InsertChild (1, table, 1)
    ; SetExtensionProp (id, "attrs",
        StringValue {|{"path":"page-shortcuts.pdf","instance":"shortcuts-test","page":"1"}|}) ];
  let attrs = Option.get (Pdf.attrs_of store id) in
  let state = { (Pdf.state_for id attrs) with page_count = 3 } in
  Hashtbl.replace Pdf.states id state;
  let name = "pdf-page" in
  let listeners = Hashtbl.find_opt Platform.window_listeners name in
  let close_name = "pdf-close" in
  let close_listeners = Hashtbl.find_opt Platform.window_listeners close_name in
  let panel_name = "pdf-panel" in
  let panel_listeners = Hashtbl.find_opt Platform.window_listeners panel_name in
  let saved_shortcuts = Ui_services.storage_get "ls-shortcuts" in
  let pages = ref [] and closed = ref false and find_requested = ref false in
  let global_command = ref false and table_scrolls = ref 0 in
  let saved_global_chord = !Editor_keys.chord_seq
  and saved_global_chord_time = !Editor_keys.chord_ms in
  Platform.add_event_listener name (fun payload ->
    pages := (match payload with
      | Js.Json.JObject fields -> List.assoc_opt "page" fields
      | _ -> None) :: !pages);
  Platform.add_event_listener close_name (fun _ -> closed := true);
  Platform.add_event_listener panel_name (function
    | Js.Json.JObject fields ->
        find_requested := List.assoc_opt "name" fields = Some (Js.Json.JString "search")
    | _ -> ());
  let press ?(repeat = false) scancode key_name modifiers =
    pages := [];
    global_command := false;
    let key = Input.key_of_sdl_scancode scancode in
    let input = Input.Key_down (key, Native_window.mods_of_keymod modifiers, repeat) in
    let handle_key = Pdf.handle_key store ~ui ~scale:1. ~key_name
      ~rect_of:(fun _ -> Lui_scene.rect 0. 0. 640. 640.) in
    let handle_default = function
      | Input.Key_down (Input.Page_down, _, _) when Lui_window.Ui.focused ui = table ->
          incr table_scrolls;
          true
      | _ -> false in
    let handled = Host_interaction.handle_key_or_default input ~handle_key ~handle_default in
    if not handled then begin
      let event = Ui_dom_native.ev_of (Js.Json.JObject ["key", Js.Json.JString key_name]) in
      Editor_keys.on_global_key
        { event with default_prevented = false;
          alt = modifiers <> 0;
          prevent_default = (fun () -> global_command := true);
          stop_immediate = (fun () -> ()) }
    end;
    Host.drain ();
    handled, !pages
  in
  let set_shortcuts value =
    Ui_services.storage_set "ls-shortcuts" value;
    Keymap_data.reload_shortcuts ()
  in
  let no_page = false, [] in
  let next_page = true, [Some (Js.Json.JNumber 2.)] in
  let alt = 0x0100 in
  let press_letter letter = press (Char.code letter - Char.code 'a' + 4) (String.make 1 letter) in
  let press_close letter =
    closed := false;
    let handled, _ = press_letter letter alt in
    handled, !closed
  in
  let press_find letter =
    find_requested := false;
    let handled, _ = press_letter letter alt in
    handled, !find_requested
  in
  Fun.protect ~finally:(fun () ->
    Hashtbl.remove Pdf.states id;
    Editor_keys.chord_seq := saved_global_chord;
    Editor_keys.chord_ms := saved_global_chord_time;
    (match listeners with
     | Some callbacks -> Hashtbl.replace Platform.window_listeners name callbacks
     | None -> Hashtbl.remove Platform.window_listeners name);
    (match close_listeners with
     | Some callbacks -> Hashtbl.replace Platform.window_listeners close_name callbacks
     | None -> Hashtbl.remove Platform.window_listeners close_name);
    (match panel_listeners with
     | Some callbacks -> Hashtbl.replace Platform.window_listeners panel_name callbacks
     | None -> Hashtbl.remove Platform.window_listeners panel_name);
    (match saved_shortcuts with
     | Some value -> Ui_services.storage_set "ls-shortcuts" value
     | None -> Ui_services.storage_remove "ls-shortcuts");
    Keymap_data.reload_shortcuts ()) (fun () ->
    set_shortcuts {|{:pdf/next-page ["alt+j" "g pagedown"] :pdf/previous-page false}|};
    let original = press_letter 'n' alt in
    let replacement = press_letter 'j' alt in
    let first_stroke = press_letter 'g' 0 in
    let second_stroke = press 78 "PageDown" 0 in
    ignore (press_letter 'h' 0);
    let orphan_h = !global_command in
    ignore (press_letter 'g' 0);
    ignore (press_letter 'h' 0);
    let go_home = !global_command in
    state.scroll_page <- Some 2;
    let disabled = press_letter 'p' alt in
    state.scroll_page <- None;
    set_shortcuts "{}";
    let default = press_letter 'n' alt in
    Lui_window.Ui.set_focused ui store table;
    let unbound_pagedown = press 78 "PageDown" 0 in
    set_shortcuts {|{:pdf/next-page ["pagedown"]}|};
    let bound_pagedown = press 78 "PageDown" 0 in
    let table_scrolls_after_tap = !table_scrolls in
    state.scroll_page <- Some 2;
    let repeated_pagedown = press ~repeat:true 78 "PageDown" 0 in
    state.scroll_page <- Some 3;
    let repeated_at_end = press ~repeat:true 78 "PageDown" 0 in
    let table_scrolls = !table_scrolls in
    let chord_timeout =
      set_shortcuts {|{:pdf/next-page ["n n"]}|};
      state.scroll_page <- Some 1;
      let first_stroke = press_letter 'n' 0 in
      state.shortcut_keys.time <- Ui_services.time_now () -. 1200.;
      let second_stroke = press ~repeat:true 17 "n" 0 in
      Keymap_data.reset_chord state.shortcut_keys;
      state.scroll_page <- Some 1;
      let first_tap = press_letter 'n' 0 in
      state.shortcut_keys.time <- Ui_services.time_now () -. 1800.;
      let expired = press_letter 'n' 0 in
      let fresh = press_letter 'n' 0 in
      first_stroke = no_page && second_stroke = next_page
      && first_tap = no_page && expired = no_page && fresh = next_page
    in
    set_shortcuts "{}";
    let default_close = press_close 'x' in
    set_shortcuts {|{:pdf/close ["alt+j"]}|};
    let original_close = press_close 'x' in
    let rebound_close = press_close 'j' in
    set_shortcuts {|{:pdf/close []}|};
    let disabled_close = press_close 'x' in
    set_shortcuts "{}";
    let default_find = press_find 'f' in
    set_shortcuts {|{:pdf/find ["alt+j"]}|};
    let old_find = press_find 'f' in
    let rebound_find = press_find 'j' in
    set_shortcuts {|{:pdf/find []}|};
    let disabled_find = press_find 'f' in
    set_shortcuts "{}";
    let editor = 5 in
    List.iter (Lui_store.apply_op store)
      [CreateNode (editor, TextField); InsertChild (1, editor, 2)];
    Lui_window.Ui.set_focused ui store editor;
    let find_while_editing = press_find 'f' in
    Lui_window.Ui.set_focused ui store 0;
    let frame = Lui_scene.rect 0. 0. 640. 640. in
    let geom = Pdf.geometry (Pdf.pdf_context 1. frame) attrs frame in
    let arrow_down = 81 and page_down = 78 in
    let home = 74 and end_key = 77 in
    state.scroll_y <- 0.;
    let before_click = press arrow_down "ArrowDown" 0 in
    ignore (Pdf.handle_pointer_press ~focused:0 ~hit_path:(fun () -> [id]));
    state.scroll_y <- 0.;
    let clicked_arrow = press arrow_down "ArrowDown" 0 in
    let arrow_scroll = state.scroll_y in
    state.scroll_y <- 0.;
    let clicked_page = press page_down "PageDown" 0 in
    let page_scroll = state.scroll_y in
    let clicked_end = press end_key "End" 0 in
    let last_page = Pdf.unscrolled_page state attrs geom 3 in
    let at_bottom = state.anchor_page = 3 && state.scroll_page = Some 3
      && Float.abs
        (state.scroll_y -. (last_page.h +. 2. *. geom.page_margin -. geom.content.h)) < 0.5 in
    let clicked_home = press home "Home" 0 in
    let at_top = state.anchor_page = 1 && state.scroll_y = 0.
      && state.scroll_page = Some 1 in
    let space = 44 and shift = 0x0001 in
    let button = 6 in
    List.iter (Lui_store.apply_op store)
      [CreateNode (button, Button); InsertChild (1, button, 3)];
    Lui_window.Ui.set_focused ui store table;
    ignore (Pdf.handle_pointer_press ~focused:table ~hit_path:(fun () -> [id]));
    let clicked_space = press space " " 0 in
    let space_scroll = state.scroll_y in
    let clicked_shift_space = press space " " shift in
    let shift_space_scroll = state.scroll_y in
    Lui_window.Ui.set_focused ui store button;
    let focused_space = press space " " 0 in
    let focused_space_scroll = state.scroll_y in
    Lui_window.Ui.set_focused ui store 0;
    state.drag <- Some Pdf.{ node = id; area = false; x0 = 0.; y0 = 0.; x1 = 0.; y1 = 0. };
    state.scroll_y <- 0.;
    let drag_arrow = press arrow_down "ArrowDown" 0 in
    let drag_scroll = state.scroll_y in
    state.drag <- None;
    ignore (Pdf.handle_pointer_press ~focused:0 ~hit_path:(fun () -> []));
    state.scroll_y <- 0.;
    let outside_arrow = press arrow_down "ArrowDown" 0 in
    let outside_scroll = state.scroll_y in
    List.iter (Lui_store.apply_op store)
      [CreateNode (dialog, Dialog); InsertChild (1, dialog, 1)];
    let under_dialog = press_letter 'n' alt in
    let close_under_dialog = press_close 'x' in
    let find_under_dialog = press_find 'f' in
    let failures = List.filter_map (fun (message, passed) ->
        if passed then None else Some message)
      [ "PDF page shortcuts must follow the effective binding",
        original = no_page && replacement = next_page && disabled = no_page
        && second_stroke = next_page && default = next_page
      ; "A PDF prefix must reach Go Home and a completed PDF chord must clear it",
        first_stroke = no_page && go_home && not orphan_h
      ; "PDF chords should match within 1500 ms and restart after expiration", chord_timeout
      ; "PDF Close must follow the effective binding and respect modal input",
        default_close = (true, true) && original_close = (false, false)
        && rebound_close = (true, true) && disabled_close = (false, false)
        && close_under_dialog = (false, false)
      ; "PDF Find must follow the effective binding and respect editable and modal input",
        default_find = (true, true) && old_find = (false, false)
        && rebound_find = (true, true) && disabled_find = (false, false)
        && find_while_editing = (false, false) && find_under_dialog = (false, false)
      ; "Focused All Pages should scroll only when no PDF shortcut handles PageDown",
        unbound_pagedown = (true, []) && bound_pagedown = next_page && table_scrolls_after_tap = 1
      ; "Held PDF Next should page through the document without scrolling the table",
        repeated_pagedown = (true, [Some (Js.Json.JNumber 3.)])
        && repeated_at_end = (true, []) && table_scrolls = table_scrolls_after_tap
      ; "A modal must prevent PDF page navigation behind it", under_dialog = no_page
      ; "PDF Home and End should scroll to the document boundaries and update the page",
        fst clicked_end && at_bottom && fst clicked_home && at_top
      ; "Space should scroll the clicked PDF unless a different control gained focus",
        fst clicked_space && Float.abs (space_scroll -. page_scroll) < 0.5
        && fst clicked_shift_space && shift_space_scroll = 0.
        && focused_space = no_page && focused_space_scroll = 0.
      ; "PDF keyboard scrolling should start only after clicking inside the viewer",
        before_click = no_page && outside_arrow = no_page
        && fst clicked_arrow && Float.abs (arrow_scroll -. 40.) < 0.5
        && fst clicked_page && Float.abs (page_scroll -. (0.875 *. geom.content.h)) < 0.5
        && fst drag_arrow && snd drag_arrow = [] && drag_scroll = 0. && outside_scroll = 0. ]
    in
    check (String.concat "\n" failures) (failures = []))

let () = with_test_entry (fun () ->
  Platform.install_ui_services ~paints_caret:true ~assert_owner:Native_embed.assert_entry_owner
    ~request_flush:Runtime.flush
    ~dom:{Ui_dom_native.ops with by_id=(fun identifier -> !fixture_element_by_id identifier)}
    ~timers:Ui_dom_native.timers ~files:Ui_dom_native.files;
  let wrapped =
    Edit_model.set_lines (Edit_model.create "abcdefghijkl") [0, 4; 4, 8; 8, 12]
  in
  let wrapped = Edit_model.select wrapped ~anchor:6 ~focus:6 in
  let press_soft_wrap_key m (key, shift) =
    Editor_keys.edit_key ~route:Edit_input.no_route ~conduit:Edit_input.no_conduit
      ~repeat:false "soft-wrap-line-edge" (Edit_model.key_ev ~shift key) m
  in
  List.iter (fun (keys, caret, anchor) ->
    let result = List.fold_left press_soft_wrap_key wrapped keys in
    check "Home and End stay on the row that owns the caret at a soft wrap"
      (result.caret = caret && result.anchor = anchor))
    [ ["End", false; "End", false], 8, None
    ; ["End", false; "Home", false], 4, None
    ; ["End", true; "End", true], 8, Some 6 ];
  let shorter_lines = [0, 8; 8, 12; 12, 20] in
  let shorter_model =
    Edit_model.set_lines (Edit_model.create "abcdefghijklmnopqrst") shorter_lines
  in
  let shorter_model = Edit_model.select shorter_model ~anchor:5 ~focus:5 in
  let shorter_conduit =
    { Edit_input.no_conduit with
      caret_rect = (fun ?(upstream = false) caret ->
        let row = Edit_model.caret_line { shorter_model with caret; caret_upstream = upstream } in
        let lo, _ = List.nth shorter_lines row in
        Some { Edit_input.x = caret - lo; y = 10 * row; w = 0; h = 10 })
    ; offset_at = (fun ~x ~y ->
        let lo, hi = List.nth shorter_lines (y / 10) in
        Some (min hi (lo + x)))
    }
  in
  let at_end = press_soft_wrap_key shorter_model ("End", false) in
  let shorter = Editor_keys.edit_key ~route:Edit_input.no_route ~conduit:shorter_conduit
    ~repeat:false "soft-wrap-line-edge" (Edit_model.key_ev "ArrowDown") at_end in
  check "Down from End followed by Home stays on the shorter wrapped row"
    (shorter.caret = 12 && (press_soft_wrap_key shorter ("Home", false)).caret = 8);
  if Sys.win32 then begin
    let source = "alpha bravo\ncharlie delta\necho foxtrot" in
    let caret = 16 in
    let model = { (Edit_model.create source) with caret } in
    List.iter (fun (key, shift, expected_caret) ->
      let key =
        Edit_model.key_ev ~ctrl:true ~shift key
        |> Editor_keys.normalize_nonmac_key
      in
      let result =
        Editor_keys.edit_key ~route:Edit_input.no_route ~conduit:Edit_input.no_conduit
          ~repeat:false "document-boundary" key model
      in
      let expected_anchor = if shift then Some caret else None in
      check "Windows Ctrl+Home/End moves or extends selection to the block boundary"
        (result.source = source && result.caret = expected_caret
         && result.anchor = expected_anchor))
      [ "Home", false, 0; "End", false, String.length source
      ; "Home", true, 0; "End", true, String.length source ];
    let model = { (Edit_model.create "alpha  bravo  charlie") with caret = 10 } in
    let key = Edit_model.key_ev ~ctrl:true "Delete" in
    let result =
      Editor_keys.edit_key ~route:Edit_input.no_route ~conduit:Edit_input.no_conduit
        ~repeat:false "word-delete" key model
    in
    check "Windows Ctrl+Delete removes text through the next word start"
      (result.source = "alpha  bracharlie" && result.caret = 10);
    let key = Edit_model.key_ev ~ctrl:true "Backspace" in
    List.iter (fun (source, caret, expected_source, expected_caret) ->
      let model = { (Edit_model.create source) with caret } in
      let result =
        Editor_keys.edit_key ~route:Edit_input.no_route ~conduit:Edit_input.no_conduit
          ~repeat:false "word-backspace" key model
      in
      check "Windows Ctrl+Backspace treats a hard line break as a separate boundary"
        (result.source = expected_source && result.caret = expected_caret))
      [ "alpha  bravo\ncharlie  delta", 13, "alpha  bravocharlie  delta", 12
      ; "alpha  bravo\n  charlie  delta", 15, "alpha  bravo\ncharlie  delta", 13 ];
    List.iter (fun (caret, shift, expected_anchor) ->
      let model = { (Edit_model.create "alpha bravo\n  charlie delta") with caret } in
      let key =
        Edit_model.key_ev ~ctrl:true ~shift "ArrowLeft"
        |> Editor_keys.normalize_nonmac_key
      in
      let result =
        Editor_keys.edit_key ~route:Edit_input.no_route ~conduit:Edit_input.no_conduit
          ~repeat:false "word-left" key model
      in
      check "Windows Ctrl(+Shift)+Left stops at the start of the hard line"
        (result.source = model.source && result.caret = 12
         && result.anchor = expected_anchor))
      [ 12, false, None; 14, true, Some 14 ];
    let lines = [0, 2; 2, 4; 5, 9; 9, 13; 14, 16; 16, 18] in
    let model = Edit_model.set_lines (Edit_model.create "abcd\nefghijkl\nmnop") lines in
    let conduit =
      { Edit_input.no_conduit with
        caret_rect = (fun ?(upstream = false) caret ->
          let row = Edit_model.caret_line { model with caret; caret_upstream = upstream } in
          let lo, _ = List.nth lines row in
          Some { Edit_input.x = caret - lo; y = 10 * row; w = 0; h = 10 })
      ; offset_at = (fun ~x ~y ->
          let lo, hi = List.nth lines (y / 10) in
          Some (min hi (lo + x)))
      }
    in
    List.iter (fun (key, caret, expected_caret) ->
      let model = { model with caret } in
      let key =
        Edit_model.key_ev ~ctrl:true ~shift:true key
        |> Editor_keys.normalize_nonmac_key
      in
      let result =
        Editor_keys.edit_key ~route:Edit_input.no_route ~conduit
          ~repeat:false "paragraph-selection" key model
      in
      check "Windows Ctrl+Shift vertical arrows extend selection by hard line"
        (result.source = model.source && result.anchor = Some caret
         && result.caret = expected_caret))
      [ "ArrowUp", 10, 3; "ArrowDown", 6, 15
      ; "ArrowUp", 3, 0; "ArrowDown", 15, 18 ]
  end;
  check_explicit_title_rows ();
  check_explicit_rtl_title_row ();
  check_explicit_title_text_box_hit ();
  check_inline_html_title_hit ();
  check_inline_timestamp_title_hit ();
  check_function_macro_title_hit ();
  check_unknown_macro_title_hit ();
  check_display_math_prose_hits ();
  check_named_emoji_title_hit ();
  check_hiccup_title_hit ();
  test_published_url_refresh ();
  check_pdf_page_shortcuts ();
  reset_view_state ();
  test_display_math ();
  let zotero_config =
    Wire.Map
      [ ( Wire.String "research"
        , Wire.Map
            [ Wire.Keyword "zotero-data-directory", Wire.String "/tmp/zotero-data" ] ) ]
  in
  check "Zotero settings fall back to the available profile"
    (Render_inline.zotero_setting (Some zotero_config) "zotero-data-directory"
     = Some "/tmp/zotero-data");
  let validate_tweet_embed () =
    let tweet_store = Lui_store.create () in
    let backend =
      { backend_profile = profile MacOS GenericHost
      ; apply_batch = (fun batch -> Lui_store.apply_batch tweet_store batch; true) }
    in
    let registry = Lui_extension.registry () in
    Logseq_el.register_all registry;
    Logseq_katex.register registry;
    Logseq_codemirror.register registry;
    Logseq_editor.register registry;
    let app =
      Lui_app.create_with_extensions backend registry Model.initial
        (fun model () -> model)
        (fun _ctx _ms _ ->
          Lui_elements.column [ Render.wrap "before {{tweet 20}} after" ])
    in
    Fun.protect
      ~finally:(fun () -> ignore (Lui_app.dispose app))
      (fun () ->
        ignore (Lui_app.start app);
        ignore (Lui_app.flush app);
        let tweet =
          List.find_opt
            (fun id ->
              Lui_store.string_prop tweet_store id "style-class" = Some "tweet-embed")
            (Lui_store.preorder tweet_store)
        in
        match tweet with
        | None -> check "Native tweet embed mounts" false
        | Some id ->
            check "Native tweet embed carries width and minimum height"
              (Lui_store.string_prop tweet_store id "width" = Some "100%"
               && Lui_store.string_prop tweet_store id "min-height" = Some "240px");
            let layout = Lui_layout.create () in
            Lui_layout.sync ~scale:1.
              ~measure:(fun _id text _width _height ->
                Some (float_of_int (String.length text) *. 8., 24.))
              ~width:1440. ~height:900. layout tweet_store;
            let text_node value =
              List.find_opt
                (fun node -> Lui_store.string_prop tweet_store node "text" = Some value)
                (Lui_store.preorder tweet_store)
            in
            (match Lui_layout.rect layout id, text_node "before ", text_node " after" with
             | Some rect, Some before, Some after ->
                 check "Native tweet embed fills the wrapping layout width"
                   (rect.Lui_scene.w >= 1439.5 && rect.Lui_scene.h >= 240.);
                 let wrap_parent = Lui_store.parent tweet_store id in
                 check "Native tweet embed stays in the block-title wrapping flow"
                   ((match wrap_parent with
                     | Some parent ->
                         Lui_store.string_prop tweet_store parent "style-class"
                         = Some "block-title-wrap"
                     | None -> false)
                    && Lui_store.parent tweet_store before = wrap_parent
                    && Lui_store.parent tweet_store after = wrap_parent);
                 (match Lui_layout.rect layout before, Lui_layout.rect layout after with
                  | Some before_rect, Some after_rect ->
                      check "Native full-width tweet embed separates surrounding text"
                        (before_rect.Lui_scene.y +. before_rect.Lui_scene.h <= rect.Lui_scene.y
                         && after_rect.Lui_scene.y >= rect.Lui_scene.y +. rect.Lui_scene.h)
                  | _ -> check "Native tweet surrounding text layout" false)
             | _ -> check "Native tweet embed layout rect" false));
    let table_store = Lui_store.create () in
    let table_backend =
      { backend_profile = profile MacOS GenericHost
      ; apply_batch = (fun batch -> Lui_store.apply_batch table_store batch; true) }
    in
    let uuid = "11111111-1111-4111-8111-111111111111" in
    let table_model =
      { Model.initial with Model.repo = Some "tweet-table-fixture" }
    in
    let previous_read_model = !Runtime.read_model in
    let previous_model_source = !Runtime.model_source in
    Runtime.read_model := (fun () -> table_model);
    Render_inline.prime_pull_meta ~name:"tweet-ref" ~uuid
      ~entity:(Wire.Map [ Wire.Keyword "block/title", Wire.String "{{tweet 20}}" ]);
    let table_app =
      Lui_app.create_with_extensions table_backend registry table_model
        (fun model () -> model)
        (fun _ctx ms _ ->
          Runtime.model_source := Some ms;
          Lui_elements.column
            (Render_inline.parse ~table:true
               ("before [[" ^ uuid ^ "]] after")))
    in
    Fun.protect
      ~finally:(fun () ->
        ignore (Lui_app.dispose table_app);
        Runtime.read_model := previous_read_model;
        Runtime.model_source := previous_model_source;
        Render_inline.invalidate_pull_caches ())
      (fun () ->
        ignore (Lui_app.start table_app);
        ignore (Lui_app.flush table_app);
        let nodes = Lui_store.preorder table_store in
        check "Table tweet references render literal macro text"
          (List.exists
             (fun id ->
               Lui_store.string_prop table_store id "text"
               = Some "{{twitter 20}}")
             nodes);
        check "Table tweet references do not mount embeds"
          (not
             (List.exists
                (fun id ->
                  Lui_store.string_prop table_store id "style-class"
                  = Some "tweet-embed")
                nodes)));
    print_endline "native tweet embed dimensions: OK"
  in
  validate_tweet_embed ();
  let validate_macro_warning_block_flow () =
    let warning_store = Lui_store.create () in
    let backend =
      { backend_profile = profile MacOS GenericHost
      ; apply_batch = (fun batch -> Lui_store.apply_batch warning_store batch; true) }
    in
    let registry = Lui_extension.registry () in
    Logseq_el.register_all registry;
    Logseq_katex.register registry;
    Logseq_codemirror.register registry;
    Logseq_editor.register registry;
    let app =
      Lui_app.create_with_extensions backend registry Model.initial
        (fun model () -> model)
        (fun _ctx _ms _ ->
          Lui_elements.column [ Render.wrap "before {{query (page foo)}} after" ])
    in
    Fun.protect
      ~finally:(fun () -> ignore (Lui_app.dispose app))
      (fun () ->
        ignore (Lui_app.start app);
        ignore (Lui_app.flush app);
        let warning =
          List.find_opt
            (fun id ->
              Lui_store.string_prop warning_store id "style-class" = Some "warning")
            (Lui_store.preorder warning_store)
        in
        match warning with
        | None -> check "Native macro warning mounts" false
        | Some id ->
            let layout = Lui_layout.create () in
            Lui_layout.sync ~scale:1.
              ~measure:(fun _id text _width _height ->
                Some (float_of_int (String.length text) *. 8., 24.))
              ~width:1440. ~height:900. layout warning_store;
            let text_node value =
              List.find_opt
                (fun node -> Lui_store.string_prop warning_store node "text" = Some value)
                (Lui_store.preorder warning_store)
            in
            (match Lui_layout.rect layout id, text_node "before ", text_node " after" with
             | Some rect, Some before, Some after -> (
                 check "Native macro warning fills the wrapping layout width"
                   (rect.Lui_scene.w >= 1439.5 && rect.Lui_scene.h >= 24.);
                 check "Native macro warning message remains visible"
                   (List.exists
                      (fun node ->
                        match Lui_store.string_prop warning_store node "text" with
                        | Some text ->
                            Str_util.contains text "{{query}} is deprecated"
                        | None -> false)
                      (Lui_store.preorder warning_store));
                 match Lui_layout.rect layout before, Lui_layout.rect layout after with
                 | Some before_rect, Some after_rect ->
                     check "Native macro warning breaks surrounding inline text"
                       (before_rect.Lui_scene.y +. before_rect.Lui_scene.h <= rect.Lui_scene.y
                        && after_rect.Lui_scene.y >= rect.Lui_scene.y +. rect.Lui_scene.h)
                 | _ -> check "Native macro warning surrounding text layout" false)
             | _ -> check "Native macro warning layout rect" false));
    print_endline "native macro warning block flow: OK"
  in
  validate_macro_warning_block_flow ();
  let store=Lui_store.create () and ui=Lui_window.Ui.create () in
  let rects=Lui_window.Rects.create () in
  List.iter (Lui_store.apply_op store)
    [CreateNode (9100,Root);CreateNode (9101,Box);InsertChild (9100,9101,0);
     SetProp (9101,AccessibilityIdentifier,StringValue "picker-option")];
  Hashtbl.replace rects 9101 (Lui_scene.rect 640. 480. 416. 40.);
  let env : Host_requests.env = {
    store;ui;rects;rect_of=Lui_window.Rects.get rects;scale=(fun () -> 2.);
    measure=(fun _ _ -> 0.,0.);
    image_size_of=(fun _ -> None);text_flow=(fun _ -> None);text_layout=(fun _ _ -> failwith "Unexpected text layout");
    apply_batch=(fun _ -> ());apply_actions=(fun _ -> ());set_ime_rect=(fun _ -> ());
    focused_text_input=(fun _ -> ());toggle_native_performance=(fun () -> ());
    repaint=(fun () -> ())} in
  let previous_op = !Host.host_op and requests=Queue.create () in
  Fun.protect ~finally:(fun () -> Host.host_op:=previous_op) (fun () ->
    Host.host_op:=(fun op payload ->
      check "Rectangle measurement uses the existing host operation" (op="dom-op");
      let prefix="measure-node\n" in
      check "Rectangle measurement requests the host's painted node" (String.starts_with ~prefix payload);
      Queue.push (String.sub payload (String.length prefix) (String.length payload-String.length prefix)) requests);
    let seen=ref [] in
    let observe task=ignore (Ui_task.catch
      (Ui_task.bind task (fun value -> seen:=Ok value::!seen;Ui_task.resolve ()))
      (fun error -> seen:=Error error::!seen;Ui_task.resolve ())) in
    observe (Ui_services.dom_measure_rect "picker-option");
    Host.drain ();
    check "Native rectangle measurement cannot resolve before the host replies" (!seen=[]);
    let first=Queue.pop requests in
    Host_requests.dom_op env "measure-node" first;Host.drain ();
    check "Native rectangle measurement returns painted logical coordinates"
      (!seen=[Ok (320.,240.,208.,20.)] && Hashtbl.length Dom_ext.rect_requests=0);
    let task=Ui_services.dom_measure_rect "picker-option" in
    observe task;let cancelled=Queue.pop requests in
    Ui_task.cancel task;Host.drain ();
    check "Cancelling a measurement releases its pending callback"
      (Hashtbl.length Dom_ext.rect_requests=0 && List.hd !seen=Error Ui_task.Cancelled);
    Host_requests.dom_op env "measure-node" cancelled;Host.drain ();
    check "A late cancelled measurement cannot deliver a rectangle" (List.length !seen=2);
    seen:=[];
    observe (Ui_services.dom_measure_rect "picker-option");let older=Queue.pop requests in
    observe (Ui_services.dom_measure_rect "picker-option");let newer=Queue.pop requests in
    Host_requests.dom_op env "measure-node" newer;Host.drain ();
    Hashtbl.replace rects 9101 (Lui_scene.rect 800. 600. 416. 40.);
    Host_requests.dom_op env "measure-node" older;Host.drain ();
    check "Out-of-order replies keep their own measurement identity"
      (!seen=[Ok (400.,300.,208.,20.);Ok (320.,240.,208.,20.)]);
    seen:=[];
    observe (Ui_services.dom_measure_rect "missing-picker-option");
    Host_requests.dom_op env "measure-node" (Queue.pop requests);Host.drain ();
    check "A missing native measurement target rejects instead of hanging"
      (match !seen with [Error (Invalid_argument _)]->Hashtbl.length Dom_ext.rect_requests=0 | _->false));
  let selection_requests = ref 0 in
  let old_editor_state = !Editor_state.st in
  Editor_state.st := Some (Signal.state (Signal.scheduler ()) Editor_state.initial);
  Fun.protect ~finally:(fun () ->
    Host.host_op:=previous_op;
    Editor_state.st := old_editor_state) (fun () ->
    Host.host_op:=(fun op payload ->
      if op = "dom-op" && String.starts_with ~prefix:"selection-rects" payload then
        incr selection_requests);
    let bid = "selection-retry-test" in
    let previous_editing = Editor_state.editing () in
    let source = "ab\ncd" in
    Editor_state.set_silent (fun state ->
      { state with editing = Some (Editor_state.mk_editing ~uuid:bid ~buffer:source
        ~scope:"main" ~base:source ()) });
    let conduit = Option.get (Logseq_editor.conduit bid) in
    ignore (conduit.Edit_input.selection_rects (2, 6));
    let empty_reply = Js.Json.JObject
      [ "block-id", Js.Json.JString bid
      ; "first", Js.Json.JNumber 2.
      ; "last", Js.Json.JNumber 6.
      ; "rects", Js.Json.JArray [||] ] in
    Logseq_editor.note_measurement "selection-rects" empty_reply;
    ignore (conduit.Edit_input.selection_rects (2, 6));
    check "An empty native selection measurement must not terminate retries"
      (!selection_requests = 2);
    Editor_state.set_silent (fun state -> { state with editing = previous_editing }));
  print_endline "native popup rectangle handoff: OK";
  List.iter (fun (source, expected) ->
    check "Native command-palette spacing must preserve UTF-8 text"
      (Cmdk_view.display_spaces source = expected))
    [ "Oct 17th, 2026", "Oct\xc2\xa017th,\xc2\xa02026"
    ; "中文 café 😀", "中文\xc2\xa0café\xc2\xa0😀"
    ; "a\xc2\xa0b  c", "a\xc2\xa0b\xc2\xa0\xc2\xa0c"
    ; "", "" ];
  Keyboard_capture.install ();
  let before = Gc.allocated_bytes () in
  let icons = Icons.app_icon_svgs () in
  let payload = Yojson.Safe.to_string (`Assoc
    (List.map (fun (name,svg) -> name,`String svg) icons)) in
  Host_icons.install payload;
  let allocated = Gc.allocated_bytes () -. before in
  Printf.printf "native icon bootstrap allocated %.0f bytes, payload %d bytes\n%!"
    allocated (String.length payload);
  check "Native startup eagerly duplicates the complete bundled icon table"
    (allocated < 1_000_000. && String.length payload < 65536);
  List.iter (fun name ->
    check ("Lazy native icon lookup lost " ^ name) (Host_icons.svg_of name <> None))
    ["app:menu-2"; "app:search"; "app:dots"; "app:layout-sidebar-right"];
  List.iter (fun (name,svg) ->
    check ("Custom native icon changed " ^ name) (Host_icons.svg_of ("app:" ^ name) = Some svg))
    (Icons.custom_icons @ Icons.extension_icons @ Icons.status_icons @ Icons.priority_icons);
  List.iter (fun name ->
    let canonical = Icons.svg_of_children ~size:24. name
      (Icon_tabler_data.tabler_children name) in
    let builtin = List.assoc name Host_builtin_icons.all in
    List.iter (fun application_first ->
      Host_icons.install payload;
      let application () = Option.get (Host_icons.svg_of ("app:" ^ name)) in
      let framework () = Option.get (Host_icons.svg_of name) in
      let app_svg, builtin_svg =
        if application_first then let a=application () in a,framework ()
        else let b=framework () in application (),b in
      check ("Native application glyph must retain its canonical asset: " ^ name)
        (app_svg=canonical);
      check ("Native framework glyph must retain its own namespace: " ^ name)
        (builtin_svg=builtin);
      let store=Lui_store.create () in
      List.iter (Lui_store.apply_op store)
        [CreateNode (1,Icon);SetProp (1,IconName,StringValue ("app:" ^ name));
         SetProp (1,ForegroundValue,StringValue "#123456")];
      let image=Option.get (Host_icons.image_of ~hooks:icon_hooks store 2. 1
        (Lui_scene.rect 0. 0. 18. 18.)) in
      let expected=Result.get_ok (Lui_svg.render
        (Host_icons.with_color canonical "rgb(18,52,86)") ~w:36 ~h:36) in
      check ("Native application image must rasterize the canonical asset: " ^ name)
        (image.Lui_scene.ipix=expected.Lui_scene.ipix)) [true;false])
    ["search";"check";"settings";"plus";"chevron-right"];
  let replacement_search="<svg xmlns=\"http://www.w3.org/2000/svg\"><path d=\"M0 0h8\"/></svg>" in
  Host_icons.install (Yojson.Safe.to_string (`Assoc ["search",`String replacement_search]));
  check "An application override must not replace a framework glyph"
    (Host_icons.svg_of "app:search"=Some replacement_search
      && Host_icons.svg_of "search"=List.assoc_opt "search" Host_builtin_icons.all);
  Host_icons.install payload;
  check "Unknown application names must not fall through to framework aliases"
    (Host_icons.svg_of "app:refresh-cw"=None);
  let original = Option.get (Host_icons.svg_of "app:menu-2") in
  let before = Gc.allocated_bytes () in
  for _=1 to 1000 do
    check "A cached icon was converted again"
      (Option.get (Host_icons.svg_of "app:menu-2") == original)
  done;
  let lookup_bytes = (Gc.allocated_bytes () -. before) /. 1000. in
  Printf.printf "native cached SVG allocated %.0f bytes/lookup\n%!" lookup_bytes;
  check "Warm native icon lookup must not rebuild SVG data" (lookup_bytes < 128.);
  let replacement = "<svg xmlns=\"http://www.w3.org/2000/svg\"><path d=\"M0 0h4\"/></svg>" in
  Host_icons.install (Yojson.Safe.to_string (`Assoc ["menu-2",`String replacement]));
  check "An icon registry update retained a stale SVG"
    (Host_icons.svg_of "app:menu-2" = Some replacement);
  Host_icons.install payload;
  check "Replacing the icon registry retained a removed override"
    (Host_icons.svg_of "app:menu-2" = Some original);
  let store = Lui_store.create () in
  let backend = {backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let registry = Lui_extension.registry () in
  Logseq_el.register_all registry;Logseq_katex.register registry;
  Logseq_codemirror.register registry;
  Logseq_editor.register registry;
  let initial = {Model.initial with left_sidebar_open=true; right_sidebar_open=false} in
  Host.set_titlebar_left 80.;
  let app = Lui_app.create_with_extensions backend registry initial
      (fun _ next -> next) (fun _ model _ -> Chrome.shell model) in
  ignore (Lui_app.start app);
  ignore (Lui_app.flush app);
  let layout = Lui_layout.create () in
  let root = List.find (fun id ->
    Lui_store.string_prop store id "accessibility-identifier"
      = Some "app-container-wrapper") (Lui_store.preorder store) in
  let scroll = List.find (fun id ->
    Lui_store.string_prop store id "accessibility-identifier" = Some "main-content-container")
      (Lui_store.preorder store) in
  let find_class cls = List.find (fun id ->
    match Lui_store.string_prop store id "style-class" with
    | Some value -> List.mem cls (String.split_on_char ' ' value)
    | None -> false) (Lui_store.preorder store) in
  let main = find_class "cp__sidebar-main-content" in
  let sidebar = List.find (fun id ->
    Lui_store.string_prop store id "accessibility-identifier" = Some "left-sidebar")
    (Lui_store.preorder store) in
  let left_menu = List.find (fun id ->
    Lui_store.string_prop store id "accessibility-identifier" = Some "left-menu")
    (Lui_store.preorder store) in
  Lui_layout.sync ~scale:2. ~width:2880. ~height:1800. layout store;
  let menu_rect = Option.get (Lui_layout.rect layout left_menu) in
  let sidebar_rect = Option.get (Lui_layout.rect layout sidebar) in
  check (Printf.sprintf "Native titlebar toggle x=%.0f w=%.0f exceeds sidebar x=%.0f w=%.0f" menu_rect.x menu_rect.w sidebar_rect.x sidebar_rect.w)
    (menu_rect.x >= 160. && menu_rect.x +. menu_rect.w <= sidebar_rect.x +. sidebar_rect.w);
  Host.set_titlebar_left 0.;
  ignore (Lui_app.send app {initial with left_sidebar_open=false});
  ignore (Lui_app.flush app);
  Lui_layout.sync ~scale:2. ~width:2880. ~height:1800. layout store;
  let closed_menu = List.find (fun id ->
    Lui_store.string_prop store id "accessibility-identifier" = Some "left-menu")
      (Lui_store.preorder store) in
  let closed_menu_rect = Option.get (Lui_layout.rect layout closed_menu) in
  check (Printf.sprintf "Zero titlebar inset must leave controls at the window origin, got %.2f" closed_menu_rect.x)
    (abs_float closed_menu_rect.x <= 0.01);
  let closed_scroll = Option.get (Lui_layout.rect layout scroll) in
  check "Closed native docks must release their divider widths"
    (abs_float (closed_scroll.w -. 2880.) <= 0.01);
  Host.set_titlebar_left 80.;
  ignore (Lui_app.send app initial);
  ignore (Lui_app.flush app);
  List.iter (fun (width,height) ->
    Lui_layout.sync ~scale:2. ~width ~height layout store;
    let viewport = Option.get (Lui_layout.rect layout scroll) in
    let content = Option.get (Lui_layout.rect layout main) in
    let expected_width = min 1920. (viewport.w -. 96.) in
    let expected_x = viewport.x +. 64. +. (viewport.w -. 96. -. expected_width) /. 2. in
    check (Printf.sprintf "Main content width %.0f does not match %.0f at %.0f" content.w expected_width width)
      (abs_float (content.w -. expected_width) <= 2.);
    check "Main content is not centered within the padded viewport"
      (abs_float (content.x -. expected_x) <= 2.);
    check "Journals must retain the production 32-point top spacing"
      (content.y >= viewport.y +. 64.)) [2880.,1800.; 2000.,1200.; 1280.,900.];
  let inner = find_class "left-sidebar-inner" in
  let splits = List.filter (fun id -> Lui_store.kind store id="split")
    (Lui_store.preorder store) in
  let left_split = List.find (fun id -> Lui_store.parent store sidebar=Some id) splits in
  Lui_layout.sync ~scale:2. ~width:2880. ~height:1800. layout store;
  let left_edge=Option.get (Lui_layout.rect layout sidebar)
  and main_edge=Option.get (Lui_layout.rect layout scroll) in
  check "The left dock resize handle must not reserve content width"
    (abs_float (main_edge.x-.left_edge.x-.left_edge.w)<0.01);
  let expanded = (Option.get (Lui_layout.rect layout inner)).Lui_scene.w in
  let expanded_value=Option.get (Lui_store.float_prop store left_split "first-pane-width") in
  Lui_store.apply_op store (SetProp (left_split,FirstPaneWidth,FloatValue 30.));
  Lui_layout.sync ~scale:2. ~width:2880. ~height:1800. layout store;
  let contracted = (Option.get (Lui_layout.rect layout inner)).Lui_scene.w in
  check "Narrowing the sidebar reflows its text and titlebar controls together"
    (contracted >= expanded -. 2.);
  Lui_store.apply_op store (SetProp (left_split,FirstPaneWidth,FloatValue expanded_value));
  Lui_layout.sync ~scale:2. ~width:2880. ~height:1800. layout store;
  let right_split = Option.get (Lui_store.parent store left_split) in
  let right_sidebar = List.find (fun id ->
    Lui_store.string_prop store id "accessibility-identifier" = Some "right-sidebar")
    (Lui_store.preorder store) in
  ignore (Lui_app.send app {initial with right_sidebar_open=true});
  ignore (Lui_app.flush app);
  Lui_layout.sync ~scale:2. ~width:2880. ~height:1800. layout store;
  let main_edge=Option.get (Lui_layout.rect layout left_split)
  and right_edge=Option.get (Lui_layout.rect layout right_sidebar) in
  check "The right dock resize handle must not reserve content width"
    (abs_float (right_edge.x-.main_edge.x-.main_edge.w)<0.01);
  let expanded_value=Option.get (Lui_store.float_prop store left_split "first-pane-width")
  and right_value=Option.get (Lui_store.float_prop store right_split "value") in
  List.iter (fun (split,pane,endpoint) ->
    Lui_layout.sync ~scale:2. ~width:2880. ~height:1800. layout store;
    let rects = Lui_window.Rects.create () in
    List.iter (fun id -> Option.iter (Hashtbl.replace rects id)
      (Lui_layout.rect layout id)) (Lui_store.preorder store);
    let first = List.hd (Lui_store.child_ids store split) in
    let first_rect = Lui_window.Rects.get rects first in
    let x = (first_rect.x +. first_rect.w) /. 2. +. (if split=left_split then 0.5 else 2.5) in
    let ui = Lui_window.Ui.create () in
    Lui_window.Ui.set_scale ui 2.;
    ignore (Lui_window.Ui.handle ui store rects
      (Lui_window.Input.Button_down (x,200.,Lui_window.Input.Left,1,Lui_window.Input.mods_none)));
    ignore (Lui_window.Ui.handle ui store rects
      (Lui_window.Input.Button_up (endpoint,200.,Lui_window.Input.Left,Lui_window.Input.mods_none)));
    Lui_layout.sync ~scale:2. ~width:2880. ~height:1800. layout store;
    check (Printf.sprintf "Dragging native sidebar %d leaves %.1f points (split %d, value %.4f)"
      pane ((Option.get (Lui_layout.rect layout pane)).Lui_scene.w /. 2.) split
      (Option.get (Lui_store.float_prop store split (if split=left_split then "first-pane-width" else "value"))))
      ((Option.get (Lui_layout.rect layout pane)).Lui_scene.w >= 479.);
    Lui_store.apply_op store (SetProp (left_split,FirstPaneWidth,FloatValue expanded_value));
    Lui_store.apply_op store (SetProp (right_split,ProgressValue,FloatValue right_value)))
    [left_split,sidebar,-2000.;right_split,right_sidebar,3000.];
  ignore (Lui_app.send app initial);
  ignore (Lui_app.flush app);
  Lui_layout.sync ~scale:2. ~width:2880. ~height:1800. layout store;
  let shell_scene =
    Lui_scene.create
      ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:1 ~h:1)
      ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:1 ~h:1)
  in
  let sidebar_surface mode override =
    let snapshot = Ui_theme.snapshot mode in
    let vars = match override with
      | None -> snapshot.Ui_theme.vars
      | Some value -> ("--left-sidebar-bg-color", value)
          :: List.remove_assoc "--left-sidebar-bg-color" snapshot.vars
    in
    Theme_vars.install_snapshot (Yojson.Safe.to_string (`Assoc
      ["mode", `String (if mode = Ui_theme.Dark then "dark" else "light");
       "vars", `Assoc (List.map (fun (key, value) -> key, `String value) vars)]));
    Theme_vars.set_dark (mode = Ui_theme.Dark);
    Lui_paint.paint
      { Lui_paint.default_hooks with
        layout = Lui_layout.layout_hook layout; color_of = Theme_vars.color_of }
      store shell_scene ~width:2880 ~height:1800 ~scale:2.
      ~clear:(Lui_scene.color 255 255 255 255);
    let expected = Option.get (Theme_vars.color_of "var(--left-sidebar-bg-color)") in
    let region = Option.get (Lui_layout.rect layout inner) in
    check "Native sidebar must paint the same semantic surface as the Web theme"
      (List.exists (function
        | Lui_scene.Fill fill -> fill.frect = region && fill.fcolor = expected
        | _ -> false) shell_scene.ops);
    let headers = List.filter (fun id ->
      match Lui_store.string_prop store id "style-class" with
      | Some value -> List.exists (fun name -> List.mem name
          (String.split_on_char ' ' value)) ["left-sidebar-top"; "hd"]
      | None -> false) (Lui_store.preorder store) in
    check (Printf.sprintf "Sidebar surface regression must include the top strip and all three section headings, got %d" (List.length headers))
      (List.length headers = 4);
    List.iter (fun id ->
      let r = Option.get (Lui_layout.rect layout id) in
      let x = r.Lui_scene.x +. r.w /. 2. and y = r.y +. r.h /. 2. in
      let covers r = x >= r.Lui_scene.x && x < r.x +. r.w
        && y >= r.y && y < r.y +. r.h in
      let surface = List.fold_left (fun result -> function
        | Lui_scene.Fill f when covers f.frect && f.fopacity = 1.
            && f.fcolor.Lui_scene.a = 255 -> Some f.fcolor
        | _ -> result) None shell_scene.ops in
      check "Sidebar titlebar and section headings must retain the body background"
        (surface = Some expected)) headers;
    check "Native sidebar must not expose a separate material through its theme surface"
      (not (List.exists (function Lui_scene.Hole h ->
        let r = h.Lui_scene.hrect in
        r.x < region.x +. region.w && r.x +. r.w > region.x
        && r.y < region.y +. region.h && r.y +. r.h > region.y
        | _ -> false) shell_scene.ops))
  in
  sidebar_surface Ui_theme.Light None;
  sidebar_surface Ui_theme.Dark None;
  sidebar_surface Ui_theme.Light (Some "#e3f1e9");
  let sidebar_state = Option.get (Sidebar_state.current ()) in
  Signal.set sidebar_state.open_menu "repos";
  ignore (Lui_app.flush app);
  Lui_layout.sync ~scale:2. ~width:2880. ~height:1800. layout store;
  let graph_popup = find_class "repos-list" in
  let popup_rect = Option.get (Lui_layout.rect layout graph_popup) in
  let graph_actions = List.filter (fun id ->
    Lui_query.is_desc store id graph_popup && Lui_store.kind store id="button")
    (Lui_store.preorder store) in
  let quick_action_labels =
    List.map I18n.t
      [ "graph/create-db"; "import/notes"; "graph.add-existing/action"; "graph/all-graphs" ]
  in
  check "Graph quick actions must use the shared button interaction and appearance"
    (List.length graph_actions = List.length quick_action_labels);
  check "Graph quick actions must expose accessible button names on every host"
    (List.map (fun id -> Lui_store.string_prop store id "accessibility-label") graph_actions
     = List.map Option.some quick_action_labels);
  let expected_height = 22. +. 32. *. float (List.length quick_action_labels) in
  check (Printf.sprintf "Native graph menu height %.1f differs from the %.1f-point reference"
    (popup_rect.h /. 2.) expected_height)
    (abs_float (popup_rect.h -. 2. *. expected_height) < 0.1);
  List.iteri (fun index id ->
    let r = Option.get (Lui_layout.rect layout id) in
    check "Graph quick actions lose the reference 32-point rows and footer insets"
      (abs_float (r.x-.popup_rect.x-.10.)<0.1
       && abs_float (r.y-.popup_rect.y-.22.-.float index*.64.)<0.1
       && abs_float (r.w-.572.)<0.1 && abs_float (r.h-.64.)<0.1)) graph_actions;
  Signal.set sidebar_state.open_menu "";
  ignore (Lui_app.flush app);
  let saved_worker = !Runtime.worker in
  Runtime.worker := Some {Worker_client.invoke_fn=(fun _ _ ->
      Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()));
    on_message=(fun _ _ -> ());
    dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
  let graph_model={initial with Model.repo=Some "logseq_db_Demo";
    repos=["logseq_db_Demo";"logseq_db_Other"]} in
  ignore (Lui_app.send app graph_model);
  Signal.set sidebar_state.open_menu "repos";
  ignore (Lui_app.flush app);
  let popup_texts () =
    let popup=find_class "repos-list" in
    List.filter_map (fun id ->
      if Lui_query.is_desc store id popup then Lui_store.string_prop store id "text"
      else None) (Lui_store.preorder store) in
  check "Native graph switch must show other graphs from the model without visiting All graphs"
    (List.mem "Other" (popup_texts ()) && not (List.mem "Demo" (popup_texts ()))
      && List.mem (I18n.t "graph.switch/prompt") (popup_texts ()));
  let graph_popup_id=find_class "repos-list" in
  let native_items =
    match Host_interaction.native_menu_spec store graph_popup_id ~x:12. ~y:80. with
    | Some (`Assoc spec) ->
        (match List.assoc_opt "items" spec with Some (`List items) -> items | _ -> [])
    | _ -> [] in
  let actions = List.filter_map (function
    | `Assoc item ->
        (match List.assoc_opt "label" item, List.assoc_opt "enabled" item,
               List.assoc_opt "tag" item with
         | Some (`String name), Some (`Bool true), Some (`Int tag)
           when Lui_store.bool_prop store tag "press-enabled" -> Some name
         | _ -> None)
    | _ -> None) native_items in
  check "The AppKit graph menu exposes the graph switch and all quick actions"
    (actions = "Other" :: quick_action_labels);
  ignore (Lui_app.send app {graph_model with repos=graph_model.repos@["logseq_db_Added"]});
  ignore (Lui_app.flush app);
  check "An open native graph switch must follow graph-list updates"
    (List.mem "Added" (popup_texts ()));
  check "Graph-list updates must preserve the open popup and its anchor lifecycle"
    (find_class "repos-list"=graph_popup_id);
  ignore (Lui_app.send app {graph_model with repos=["logseq_db_Demo"]});
  ignore (Lui_app.flush app);
  check "A single-graph native switch must remove stale rows and its switch heading"
    (not (List.mem "Other" (popup_texts ()))
      && not (List.mem "Added" (popup_texts ()))
      && not (List.mem (I18n.t "graph.switch/prompt") (popup_texts ())));
  Signal.set sidebar_state.open_menu "";
  ignore (Lui_app.flush app);
  let previous_auth = !Platform.auth_tokens
  and previous_remote = !Graphs_ops.remote_cache
  and previous_host_op = !Host.host_op in
  Fun.protect ~finally:(fun () ->
    Platform.auth_tokens := previous_auth;
    Graphs_ops.remote_cache := previous_remote;
    Host.host_op := previous_host_op;
    Signal.set sidebar_state.open_menu "") (fun () ->
    let repo = "logseq_db_Cloud fixture & copy" in
    let name = "Cloud fixture & copy" in
    Platform.auth_tokens := ["id-token", "fixture"];
    Graphs_ops.set_remote_graphs [
      { name; uuid = "11111111-1111-4111-8111-111111111111"; e2ee = true;
        role = "manager"; ready = true; schema_version = None; created_at = None }];
    let requests = ref [] in
    Host.host_op := (fun kind payload ->
      if kind = "open-url" then requests := payload :: !requests);
    ignore (Lui_app.send app {graph_model with repos = ["logseq_db_Demo"]});
    Signal.set sidebar_state.open_menu "repos";
    ignore (Lui_app.flush app);
    let graph_row () =
      let popup = find_class "repos-list" in
      let rows = List.filter (fun id ->
        Lui_query.is_desc store id popup && Lui_store.kind store id = "menu-item"
        && Lui_store.string_prop store id "text" = Some name)
        (Lui_store.preorder store) in
      match rows with [id] -> id | _ -> failwith "The cloud graph must appear once" in
    let locked id = Host_icons.icon_name store id = Some "app:lock" in
    check "The remote-only encrypted graph must offer its lock indicator" (locked (graph_row ()));
    ignore (Lui_app.send app {graph_model with repos = ["logseq_db_Demo"; repo]});
    ignore (Lui_app.flush app);
    let id = graph_row () in
    check "A downloaded encrypted graph keeps its lock" (locked id);
    let nav_req = !Graphs_ops.nav_req in
    let detail = { x = 0.; y = 0.; modifiers = 2; button = 0; target_class = "" } in
    ignore (Lui_app.dispatch_event app (PressDetail (id, detail)));
    ignore (Lui_app.dispatch_event app (Press id));
    ignore (Lui_app.flush app);
    check "Shift-click opens the selected graph once and leaves this window in place"
      (!requests = ["#/?graph-repo=logseq_db_Cloud%20fixture%20%26%20copy"]
       && !Graphs_ops.nav_req = nav_req));
  ignore (Lui_app.send app initial);
  ignore (Lui_app.flush app);
  Runtime.worker := saved_worker;
  let snapshot = Ui_theme.snapshot Ui_theme.Light in
  Theme_vars.install_snapshot (Yojson.Safe.to_string (`Assoc
    ["mode", `String "light";
     "vars", `Assoc (List.map (fun (key, value) -> key, `String value) snapshot.vars)]));
  Theme_vars.set_dark false;
  let retained = Lui_retained.create () in
  ignore (Lui_retained.tick retained ~now:0.);
  let paint_hooks =
    { Lui_paint.default_hooks with layout = Lui_layout.layout_hook layout }
  in
  Lui_retained.paint_retained retained paint_hooks store shell_scene ~width:2880
    ~height:1800 ~scale:2.
    ~clear:(Lui_scene.color 255 255 255 255)
    ();
  let idle_motion = Lui_retained.animating retained in
  ignore (Lui_retained.tick retained ~now:0.25);
  Lui_retained.paint_retained retained paint_hooks store shell_scene ~width:2880
    ~height:1800 ~scale:2.
    ~clear:(Lui_scene.color 255 255 255 255)
    ();
  check "The idle overlay carrier casts a full-window popup shadow"
    (not
       (List.exists
          (function
            | Lui_scene.Shadow shadow ->
                shadow.scast.w >= 2878. && shadow.scast.h >= 1798.
            | _ -> false)
          shell_scene.ops));
  check "The permanent overlay carrier schedules popup animation while idle"
    (not idle_motion);
  let icons = List.filter (fun id -> Lui_store.kind store id = "icon")
    (Lui_store.preorder store) in
  check "The shell must contain visible toolbar and navigation icons" (icons <> []);
  List.iter (fun id ->
    match Lui_layout.rect layout id with
    | Some rect when rect.w > 0. && rect.h > 0. ->
        (match Host_icons.image_of ~hooks:icon_hooks store 1. id rect with
         | Some image ->
             let opaque = ref false in
             for i = 3 to Bytes.length image.Lui_scene.ipix - 1 do
               if i mod 4 = 3 && Bytes.get image.ipix i <> '\000' then opaque := true
             done;
             check "A visible native icon rasterized to transparent pixels" !opaque
         | None -> failwith ("A visible native icon did not resolve: " ^
             Option.value ~default:"unknown" (Host_icons.icon_name store id)))
    | _ -> ()) icons;
  ignore (Lui_app.send app {initial with left_sidebar_open=false});
  ignore (Lui_app.flush app);
  Lui_layout.sync ~scale:2. ~width:2880. ~height:1800. layout store;
  check "Closed native sidebar must suspend retained subtree interaction"
    (Lui_store.bool_prop store sidebar "inert");
  check "Closed native sidebar controls must leave the focus sequence"
    (List.for_all (fun id -> not (Lui_query.is_desc store id sidebar))
       (Lui_focus.focusables store ~scope:None));
  let menu_ids = List.filter (fun id ->
    Lui_store.string_prop store id "accessibility-identifier" = Some "left-menu")
    (Lui_store.preorder store) in
  check "Collapsing the sidebar duplicated or removed the titlebar toggle" (List.length menu_ids = 1);
  let closed_menu_rect = Option.get (Lui_layout.rect layout (List.hd menu_ids)) in
  check "The collapsed titlebar toggle overlaps the system traffic lights"
    (closed_menu_rect.x >= 160. && closed_menu_rect.x < 200.);
  ignore (Lui_app.send app initial);
  ignore (Lui_app.flush app);
  List.iter (Lui_store.apply_op store)
    [CreateNode (100000, Box); SetProp (100000, HeightValue, IntValue 4000);
     InsertChild (main, 100000, 0)];
  List.iter (fun (width,height) ->
    Lui_layout.sync ~scale:2. ~width ~height layout store;
    let root_rect = Option.get (Lui_layout.rect layout root) in
    let scroll_rect = Option.get (Lui_layout.rect layout scroll) in
    check (Printf.sprintf "Resized shell escaped its %.0fx%.0f viewport" width height)
      (root_rect.w <= width && root_rect.h <= height);
    check "Scroll viewport consumed the header or document extent"
      (scroll_rect.h > 0. && scroll_rect.h <= height -. 96.))
    [2880.,1800.; 1280.,900.; 2000.,1200.; 800.,600.; 2880.,1800.];
  ignore (Lui_app.dispose app);
  Host.set_titlebar_left 0.;
  print_endline "native shell resize bounds: OK")

let () = with_test_entry (fun () ->
  let store = Lui_store.create () in
  let backend = {backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch;true)} in
  let caption = ref None in
  let app = Lui_app.create backend () (fun () () -> ()) (fun ctx _ _ ->
    let label = Signal.state ctx.Lui_ui.ui_scheduler "" in
    caption := Some label;
    Lui_elements.column
      [ Ui_components.icon_button ~label:"Action" ~icon:(`app "menu-2") ~size:`icon
          ~variant:`ghost ~width:24 ~height:24 ~gap:2 ~text_alignment:`end_
          ~style:(Lui_elements.Slot_style.make ~hover_background:"transparent" ()) []
      ; Ui_components.button ~variant:`ghost ~size:`lg
          ~text:(reactive Fun.id (Signal.value label)) []
      ; Ui_components.button ~text:"" ~variant:`ghost [Lui_elements.text ~value:"Child" []] ]) in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
    ignore (Lui_app.start app);
    ignore (Lui_app.flush app);
    let buttons () = List.filter (fun id -> Lui_store.kind store id = "button") (Lui_store.preorder store) in
    let action, dynamic, parent = match buttons () with
      | [a;b;c] -> a,b,c | _ -> failwith "Expected three buttons" in
    let prop = Lui_store.string_prop store in
    check "An icon button keeps its accessible name, explicit geometry and interaction overrides"
      (prop action "accessibility-label" = Some "Action"
       && Lui_store.int_prop store action "height" = Some 24
       && Lui_store.int_prop store action "width" = Some 24
       && Lui_store.int_prop store action "gap" = Some 2
       && prop action "text-alignment" = Some "end"
       && prop action "hover-background" = Some "transparent");
    check "A text child retains the normal button typography and independent hover color"
      (prop parent "font-size" = Some "0.875rem" && prop parent "white-space" = Some "nowrap"
       && prop parent "hover-background" = Some "hsl(var(--secondary) / 0.7)");
    Signal.set (Option.get !caption) "Ready";
    ignore (Lui_app.flush app);
    check "Initially empty reactive captions render with the requested typography in place"
      (buttons () = [action;dynamic;parent] && prop dynamic "text" = Some "Ready"
       && prop dynamic "font-size" = Some "1rem" && prop dynamic "white-space" = Some "nowrap"
       && Lui_store.int_prop store dynamic "height" = Some 44)))

let () = with_test_entry (fun () ->
  let store = Lui_store.create () in
  let backend = {backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch;true)} in
  let app = Lui_app.create backend () (fun () () -> ()) (fun _ _ _ ->
    Lui_elements.column ~foreground:"var(--icon-test-foreground)"
      [Ui_components.button ~text:"" ~variant:`ghost
         [Lui_elements.icon ~name:(`app "menu-2") ~point_size:16 []]]) in
  ignore (Lui_app.start app);
  ignore (Lui_app.flush app);
  let icon = List.find (fun id -> Lui_store.kind store id="icon") (Lui_store.preorder store) in
  let rect = Lui_scene.rect 0. 0. 16. 16. in
  List.iter (fun (mode,foreground) ->
    let snapshot = Ui_theme.snapshot mode in
    let vars = ("--icon-test-foreground",foreground)::snapshot.vars in
    Theme_vars.install_snapshot (Yojson.Safe.to_string (`Assoc
      ["mode",`String (if mode=Ui_theme.Dark then "dark" else "light");
       "vars",`Assoc (List.map (fun (key,value) -> key,`String value) vars)]));
    Theme_vars.set_dark (mode=Ui_theme.Dark);
    let inherited = Option.get (Host_icons.image_of ~hooks:icon_hooks store 1. icon rect) in
    Lui_store.apply_op store (SetProp (icon,ForegroundValue,StringValue foreground));
    let explicit = Option.get (Host_icons.image_of ~hooks:icon_hooks store 1. icon rect) in
    check "Native icons stop inheriting the theme color at a shared ghost button"
      (inherited.Lui_scene.ipix=explicit.Lui_scene.ipix);
    let svg = Option.get (Host_icons.svg_of "app:menu-2") in
    let expected = Result.get_ok (Lui_svg.render
      (Host_icons.with_color svg foreground) ~w:16 ~h:16) in
    check "Native SVG currentColor must retain inherited alpha"
      (inherited.Lui_scene.ipix=expected.Lui_scene.ipix);
    Lui_store.apply_op store (RemoveProp (icon,ForegroundValue));
    let button=Option.get (Lui_store.parent store icon) in
    Lui_store.apply_op store (SetProp (button,HoverForeground,StringValue "#abcdef"));
    let hover_hooks={icon_hooks with state_of=(fun id ->
      if id=button then {Lui_paint.state_neutral with hovered=true} else Lui_paint.state_neutral)} in
    let hovered=Option.get (Host_icons.image_of ~hooks:hover_hooks store 1. icon rect) in
    Lui_store.apply_op store (SetProp (icon,ForegroundValue,StringValue "#abcdef"));
    let explicit_hover=Option.get (Host_icons.image_of ~hooks:icon_hooks store 1. icon rect) in
    check "Native SVG currentColor must inherit its hovered control's foreground"
      (hovered.Lui_scene.ipix=explicit_hover.Lui_scene.ipix);
    Lui_store.apply_op store (RemoveProp (icon,ForegroundValue)))
    [Ui_theme.Light,"#123456";Ui_theme.Dark,"#eeeeee";Ui_theme.Dark,"#8acbabbf"];
  ignore (Lui_app.dispose app);
  print_endline "native icon inherited theme color: OK")

let () = with_test_entry (fun () ->
  let host = Lui_host.create ~hooks:Lui_paint.default_hooks ~layout:(module Lui_layout)
    ~measure:(fun _ _ _ _ -> Some (80.,20.))
    ~renderer:{Lui_host.name="neutral-button-theme-test";render=(fun _ -> Bytes.empty)}
    ~width:1440 ~height:900 ~scale:1. () in
  let registry = Lui_extension.registry () in
  Logseq_el.register_all registry;Logseq_katex.register registry;Logseq_codemirror.register registry;Logseq_editor.register registry;
  let app = Lui_app.create_with_extensions
    (Lui_host.backend host (profile MacOS GenericHost)) registry () (fun () () -> ())
    (fun context _ _ ->
      let sched=context.Lui_ui.ui_scheduler in
      let keymap=Signal.state sched
        {Settings_shortcuts.km_query="";km_filter=Keymap_data.All;km_collapsed=[];
         km_keys=[];km_recording=false;km_committed=false;km_revision=0;
         km_list_rev=0} in
      let created=Views_state.make ~sched ~kind:Views_state.KAllPages ~feature:"neutral-theme" ~owner:Wire.Nil in
      let state={ (Views_state.empty_vstate ()) with
        Views_state.selected=Views_state.Sset.singleton "neutral-row";
        data=Views_wire.VFlat {rows=["neutral-row"];count=1;previews=Hashtbl.create 0;qprops=[]} } in
      let table={created with Views_state.st=Signal.state sched state} in
      Lui_elements.column ~foreground:"foreground"
        [Right_sidebar_view.topbar_btn "contents" (I18n.t "page/contents") ignore;
         Settings_shortcuts.keymap_controls ~identifier:"test-keymap-controls" keymap;
         Views_table.action_bar table]) in
  ignore (Lui_app.start app);ignore (Lui_app.flush app);ignore (Lui_host.repaint host);
  let store=Lui_host.store host in
  let buttons=List.filter (fun id -> Lui_store.kind store id="button") (Lui_store.preorder store) in
  let labelled=List.filter (fun id -> Option.value (Lui_store.string_prop store id "text") ~default:""<>"") buttons in
  let contents_button = List.find (fun id ->
    Lui_store.string_prop store id "text" = Some (I18n.t "page/contents")) labelled in
  check "Native neutral fixture includes sidebar and table labels and a named key search button"
    (List.length labelled>=4 && List.exists (fun id ->
       Lui_store.string_prop store id "accessibility-label" = Some (I18n.t "keymap/search-by-keys")) buttons);
  List.iter (fun (mode,override) ->
    let snapshot=Ui_theme.snapshot mode in
    let vars=match override with None -> snapshot.vars | Some ink -> ("--foreground",ink)::List.remove_assoc "--foreground" snapshot.vars in
    Theme_vars.install_snapshot (Yojson.Safe.to_string (`Assoc
      ["mode",`String (if mode=Ui_theme.Dark then "dark" else "light");
       "vars",`Assoc (List.map (fun (key,value) -> key,`String value) vars)]));
    Theme_vars.set_dark (mode=Ui_theme.Dark);
    List.iter (fun hovered ->
      let inks=Hashtbl.create 16 in
      let scene=Lui_host.scene host in
      let expected id =
        let token =
          if id = contents_button then "foreground"
          else if Lui_store.string_prop store id "variant" = Some "outline" then
            if hovered then "hsl(var(--foreground))" else "hsl(var(--foreground) / 0.82)"
          else if hovered then "hsl(var(--secondary-foreground))" else "foreground" in
        Option.get (Theme_vars.color_of token) in
      Lui_paint.paint {Lui_paint.default_hooks with color_of=Theme_vars.color_of;
        layout=(fun id -> Lui_paint.placement_of_rect (Option.get (Lui_host.layout_rect host id)));
        state_of=(fun id -> if List.mem id buttons then {Lui_paint.state_neutral with hovered} else Lui_paint.state_neutral);
        text_ops=(fun id _ ink _ -> Hashtbl.replace inks id ink;[])}
        store scene ~width:1440 ~height:900 ~scale:1. ~clear:(Lui_scene.color 255 255 255 255);
      let color_text color = Printf.sprintf "%d,%d,%d,%d" color.Lui_scene.r color.g color.b color.a in
      List.iter (fun id -> check (Printf.sprintf "Neutral button %s hover=%b expected %s, received %s"
        (Option.get (Lui_store.string_prop store id "text")) hovered (color_text (expected id))
        (match Hashtbl.find_opt inks id with None -> "unpainted" | Some color -> color_text color))
        (Hashtbl.find_opt inks id=Some (expected id))) labelled)
      [false;true]) [Ui_theme.Light,None;Ui_theme.Dark,None;Ui_theme.Light,Some "210 50% 25%"];
  ignore (Lui_app.dispose app);Theme_vars.set_dark false;
  print_endline "native neutral control themes and hover: OK")

let () = with_test_entry (fun () ->
  let service = Option.get (Ui_services.native_performance ()) in
  let saved = service.current () and notifications = ref 0 in
  let cancel = service.subscribe (fun _ -> incr notifications) in
  let publish sample =
    let json = Yojson.Safe.from_string sample in
    let open Yojson.Safe.Util in
    Platform.update_native_performance
      {Ui_services.fps=Measured (json |> member "fps" |> to_number);
       panel_open=json |> member "panel_open" |> to_bool};
    Host.drain () in
  Fun.protect ~finally:(fun () -> cancel (); Platform.update_native_performance saved) (fun () ->
    publish "{\"fps\":120,\"panel_open\":false}";
    check "The native metrics service must publish a changed sample" (!notifications=1);
    publish "{\"fps\":120,\"panel_open\":false}";
    check "Identical native metrics samples must not notify views" (!notifications=1);
    cancel ();
    publish "{\"fps\":60,\"panel_open\":true}";
    check "A disposed native metrics subscription must not notify its view" (!notifications=1);
    check "The native metrics service must retain the latest panel state" (service.current ()).panel_open;
    List.iter (fun fps ->
      let invalid = try
        Platform.update_native_performance {fps=Measured fps;panel_open=false}; false
      with Invalid_argument _ -> true in
      check "Invalid native presentation rates must fail fast" invalid) [-1.;nan;infinity]);
  print_endline "native metrics service publication and disposal: OK")

let () = with_test_entry (fun () ->
  let module A = Lui_window.Assembly in
  let module W = Lui_window in
  let failures = ref [] in
  let expect message condition = if not condition then failures:=message::!failures in
  let previous_sidebar = !Sidebar_state.st_ref
  and previous_model_signal = !Sidebar_state.model_signal
  and previous_read = !Runtime.read_model and previous_flush = !Runtime.app_flush
  and previous_editor = !Editor_state.st
  and previous_fields = !Editor_state.field_sigs_opt
  and previous_sources = !Editor_state.extra_sources
  and previous_width = Host.inner_width () and previous_height = Host.inner_height () in
  let keys = ["ls-left-sidebar-width";"ls-left-sidebar-width-px";"ls-right-sidebar-width"] in
  let saved_storage = List.map (fun key -> key,Ui_services.storage_get key) keys in
  let listeners = Hashtbl.copy Platform.window_listeners
  and captures = Hashtbl.copy Platform.capture_listeners in
  let viewport = ref (1280.,720.) in
  let saved_performance = (Option.get (Ui_services.native_performance ())).current () in
  Fun.protect ~finally:(fun () ->
    Platform.update_native_performance saved_performance;
    Editor_state.st:=previous_editor;Editor_state.field_sigs_opt:=previous_fields;
    Sidebar_state.st_ref:=previous_sidebar;
    Sidebar_state.model_signal:=previous_model_signal;Runtime.read_model:=previous_read;
    Runtime.app_flush:=previous_flush;Editor_state.extra_sources:=previous_sources;
    Host.set_window_size previous_width previous_height;
    Hashtbl.clear Platform.window_listeners;Hashtbl.iter (Hashtbl.replace Platform.window_listeners) listeners;
    Hashtbl.clear Platform.capture_listeners;Hashtbl.iter (Hashtbl.replace Platform.capture_listeners) captures;
    List.iter (fun (key,value) -> match value with
      | Some value -> Ui_services.storage_set key value | None -> Ui_services.storage_remove key) saved_storage) (fun () ->
    Platform.update_native_performance {Ui_services.fps=Measured 60.;panel_open=false};
    List.iter (fun scale -> List.iter (fun width ->
      List.iter Ui_services.storage_remove keys;
      let mount width =
        Platform.update_native_performance {Ui_services.fps=Measured 60.;panel_open=false};
        viewport:=width,720.;Host.set_window_size width 720.;
        reset_view_state ();
        Sidebar_state.st_ref:=None;Sidebar_state.model_signal:=None;
        Hashtbl.clear Platform.window_listeners;Hashtbl.clear Platform.capture_listeners;
        let surface = A.create ~layout:(module Lui_layout) ~scale_cell:(ref scale)
          ~text:{measure=(fun _ _ -> 80.*.scale,20.*.scale);text_ops=(fun _ _ _ _ -> []);
            hit_text=(fun _ _ ~lx:_ ~ly:_ ~lw:_ ~lh:_ -> 0);
            caret_ops=(fun _ _ ~lw:_ ~lh:_ ->
              {W.Ui.c_before=Fun.id;c_after=Fun.id;c_up=Fun.id;c_down=Fun.id;
               c_rect=(fun _ -> 0.,0.,20.*.scale)})}
          ~renderer:{Lui_host.name="sidebar-geometry-test";render=(fun _ -> Bytes.empty)}
          ~width:(int_of_float (width*.scale)) ~height:(int_of_float (720.*.scale)) () in
        Lui_host.set_reduced_motion (A.host surface) true;
        let registry = Lui_extension.registry () in
        Logseq_el.register_all registry;Logseq_katex.register registry;Logseq_codemirror.register registry;Logseq_editor.register registry;
        let initial = {Model.initial with left_sidebar_open=true;right_sidebar_open=false} in
        let app = Lui_app.create_with_extensions (A.backend surface (profile MacOS GenericHost))
          registry initial (fun _ next -> next) (fun _ ms _ -> Chrome.shell ms) in
        Runtime.read_model:=(fun () -> Lui_app.model app);
        Runtime.app_flush:=(fun () -> ignore (Lui_app.flush app));
        ignore (Lui_app.start app);ignore (Lui_app.flush app);
        let refresh () = ignore (Lui_app.flush app);ignore (A.store_changed surface);ignore (A.repaint surface) in
        refresh ();
        app,surface,refresh in
      let subscriptions = Hashtbl.length Platform.native_performance_listeners in
      let app,surface,refresh = mount width in
      Fun.protect ~finally:(fun () ->
        ignore (Lui_app.dispose app);
        expect "Disposing the shell must release its native metrics subscription"
          (Hashtbl.length Platform.native_performance_listeners=subscriptions)) (fun () ->
        let store = A.store surface in
        let find name = List.find (fun id ->
          Lui_store.string_prop store id "accessibility-identifier"=Some name) (Lui_store.preorder store) in
        let left = find "left-sidebar" and right = find "right-sidebar" in
        let rect id = W.Rects.get (A.rects surface) id in
        let assert_width id expected label =
          let actual=(rect id).w/.scale in
          expect (Printf.sprintf "%s at viewport %.0f scale %.0f: %.3f rather than %.3f"
            label (fst !viewport) scale actual expected)
            (abs_float (actual-.expected)<=1./.scale+.0.01) in
        let set_model f = ignore (Lui_app.send app (f (Lui_app.model app)));refresh () in
        let resize width =
          viewport:=width,720.;
          Host.set_window_size width 720.;
          Platform.emit_event "resize" (Js.Json.JObject []);
          Lui_host.resize (A.host surface) ~width:(int_of_float (width*.scale))
            ~height:(int_of_float (720.*.scale)) ~scale;refresh () in
        let apply actions = List.iter (function W.Dispatch ev -> ignore (Lui_app.dispatch_event app ev) | _ -> ()) actions;refresh () in
        let drag first target =
          let r=rect first in
          let x=(r.x+.r.w)/.scale+.(if first=left then 0.5 else 2.5) in
          apply (A.handle surface (W.Input.Button_down (x,180.,W.Input.Left,1,W.Input.mods_none)));
          apply (A.handle surface (W.Input.Move (target,180.)));
          apply (A.handle surface (W.Input.Button_up (target,180.,W.Input.Left,W.Input.mods_none))) in
        assert_width left 246. "Cold left dock";
        let graph = List.find (fun id -> Lui_store.string_prop store id "style-class"=Some "cp__graphs-selector")
          (Lui_store.preorder store) in
        expect "Graph selector does not begin below the shared 48-point titlebar and four-point inset"
          (abs_float ((rect graph).y/.scale-.52.)<0.1);
        expect "Graph selector differs from the reference 221-point width inside a cold dock"
          (abs_float ((rect graph).w/.scale-.221.)<0.1);
        let graph_nodes = Lui_store.preorder ~root:graph store in
        let graph_icons = List.filter (fun id ->
          Lui_store.kind store id = "icon") graph_nodes in
        let selector = List.hd (List.rev graph_icons) in
        let selector_rect = rect selector and graph_rect = rect graph in
        expect "Graph selector indicator must begin twenty points before its trailing edge"
          (abs_float ((selector_rect.x-.graph_rect.x)/.scale-.201.)<0.1);
        expect "Graph selector indicator must align eight points below its top"
          (abs_float ((selector_rect.y-.graph_rect.y)/.scale-.8.)<0.1);
        expect "Graph selector indicator must retain the reference muted opacity"
          (Lui_store.float_prop store selector "opacity" = Some 0.4);
        let diagnostics = List.filter (fun id ->
          Lui_store.kind store id = "button"
          && Lui_store.string_prop store id "accessibility-label" = Some "dialog")
          (Lui_store.preorder store) in
        expect ("Native performance toggle must be an ordinary shared button; found "
          ^ String.concat ", " (List.filter_map (fun id ->
              if Lui_store.kind store id = "button" then
                Lui_store.string_prop store id "accessibility-label" else None)
              (Lui_store.preorder store)))
          (List.length diagnostics = 1);
        (match diagnostics with
         | [toggle] ->
           let publish fps panel_open =
             Platform.update_native_performance {Ui_services.fps; panel_open};
             Host.drain (); refresh () in
           publish (Measured 120.) false;
           let fps_node = List.find_opt (fun id ->
             Lui_store.string_prop store id "text" = Some "120 FPS")
             (Lui_store.preorder store) in
           expect "Native performance sample must update its shared text" (Option.is_some fps_node);
           publish (Measured 60.) true;
           expect "Native performance toggle must retain identity on a sample"
             (Lui_store.string_prop store toggle "accessibility-label" = Some "dialog");
           expect "Native performance toggle must reflect the open split panel"
             (Lui_store.bool_prop store toggle "selected");
           Option.iter (fun id -> expect "FPS text must update without remount"
             (Lui_store.string_prop store id "text" = Some "60 FPS")) fps_node;
           publish Idle true;
           Option.iter (fun id -> expect "Idle presentation must replace the numeric rate"
             (Lui_store.string_prop store id "text" = Some "Idle")) fps_node;
           publish Measuring true;
           Option.iter (fun id -> expect "Active sampling must not retain an old rate"
             (Lui_store.string_prop store id "text" = Some "Measuring FPS…")) fps_node;
           let previous_request = !Platform.host_request and requests = ref [] in
           Fun.protect ~finally:(fun () -> Platform.host_request := previous_request) (fun () ->
             Platform.host_request := (fun request -> requests := request :: !requests);
             let r = rect toggle in
             let x = (r.x+.r.w/.2.)/.scale and y=(r.y+.r.h/.2.)/.scale in
             apply (A.handle surface (W.Input.Button_down (x,y,W.Input.Left,1,W.Input.mods_none)));
             apply (A.handle surface (W.Input.Button_up (x,y,W.Input.Left,W.Input.mods_none)));
             expect "A completed native metrics click must request one toggle"
               (!requests = ["native-performance-toggle\n{}"]);
             requests := [];
             apply (A.handle surface (W.Input.Button_down (x,y,W.Input.Left,1,W.Input.mods_none)));
             apply (A.handle surface (W.Input.Move (fst !viewport-.20.,600.)));
             apply (A.handle surface (W.Input.Button_up (fst !viewport-.20.,600.,W.Input.Left,W.Input.mods_none)));
             expect "Dragging off the native metrics button must cancel its press" (!requests=[]));
           publish Unavailable false;
           expect "A missing presentation sample must hide the native performance control"
             (not (List.exists (fun id ->
                    Lui_store.string_prop store id "accessibility-identifier"=Some "native-performance-toggle")
                    (Lui_store.preorder store)))
         | _ -> ());
        Lui_host.set_reduced_motion (A.host surface) false;
        Lui_host.tick (A.host surface) ~now:0.;
        set_model (fun m -> {m with right_sidebar_open=true});
        List.iter (fun now -> Lui_host.tick (A.host surface) ~now;refresh ();
          assert_width left 246. "Right dock animation moves the left dock")
          [0.05;0.1;0.15;0.2;0.25;0.35];
        Lui_host.set_reduced_motion (A.host surface) true;refresh ();
        assert_width left 246. "Opening the right dock moves the left dock";
        assert_width right (Float.min (width*.0.3) 420.) "Default right dock";
        let left_split = Option.get (Lui_store.parent store left) in
        drag left_split (width*.0.45+.2.5);
        assert_width right (width*.0.55) "Resized right dock";
        assert_width left 246. "Resizing the right dock moves the left dock";
        List.iter (fun next -> resize next;assert_width left 246. "Window resize drifts the left dock";
          assert_width right (next*.0.55) "Window resize changes the right ratio")
          [1000.;1600.;width];
        drag left 300.5;assert_width left 300. "Resized left dock";
        List.iter (fun open_ -> set_model (fun m -> {m with right_sidebar_open=open_});
          assert_width left 300. "Toggling the right dock changes the resized left width") [false;true;false];
        List.iter (fun target -> drag left target;assert_width left 460. "Left maximum drag bound")
          [width-.10.;width-.5.];
        drag left 10.;assert_width left 240. "Left minimum drag bound";
        drag left 300.5;assert_width left 300. "Final persisted left width");
      let reopened,surface,_refresh = mount (width+.160.) in
      Fun.protect ~finally:(fun () ->
        ignore (Lui_app.dispose reopened);
        expect "Reopened shell metrics subscription must be released"
          (Hashtbl.length Platform.native_performance_listeners=subscriptions)) (fun () ->
        let left = List.find (fun id -> Lui_store.string_prop (A.store surface) id "accessibility-identifier"=Some "left-sidebar")
          (Lui_store.preorder (A.store surface)) in
        expect "Reopening at another viewport loses the resized pixel width"
          (abs_float ((W.Rects.get (A.rects surface) left).w/.scale-.300.)<0.1)))
      [1000.;1280.;1440.;1920.]) [1.;2.]);
  List.iter prerr_endline (List.rev !failures);
  check "Native sidebar reference widths, independent resize and persistence" (!failures=[]);
  print_endline "native sidebar reference widths, independent resize and persistence: OK")

let () = with_test_entry (fun () ->
  let store = Lui_store.create () in
  let backend = {backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let registry = Lui_extension.registry () in
  Logseq_editor.register registry;
  let model = Edit_model.set_lines (Edit_model.create "good")
      [0,1; 1,2; 2,3; 3,4] in
  let app = Lui_app.create_with_extensions backend registry model
      (fun _ next -> next)
      (fun context model _ ->
        let frame = Signal.state context.Lui_ui.ui_scheduler Edit_input.empty_frame in
        Edit_view.view ~model ~frame:(Signal.value frame) ~block_id:"regression"
          ~on_input:(fun _ -> ()) ~cls:"") in
  ignore (Lui_app.start app);
  ignore (Lui_app.flush app);
  let layout = Lui_layout.create () in
  let scene = Lui_scene.create
      ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:64 ~h:64)
      ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:64 ~h:64) in
  let engine = Text_engine.create ~scene:(fun () -> scene) ~scale:(fun () -> 2.)
      ~store:(fun () -> store) in
  Lui_layout.sync ~scale:2. ~width:1200. ~height:600.
    ~measure:(fun id text width _ -> Some (Text_engine.measure_text ~width engine id text))
    layout store;
  let baselines = List.filter_map (fun id ->
    match Lui_store.string_prop store id "text", Lui_layout.rect layout id with
    | Some text, Some rect when text <> "" && text <> "\226\128\139" ->
      let lines,_,y = Text_engine.text_layout engine id rect text in
      Some (y,Array.length lines.Lui_text.lay_lines)
    | _ -> None) (Lui_store.preorder store) in
  check "Native editor reused stale visual breaks as explicit paragraph breaks"
    (baselines <> [] && List.for_all (fun (y,count) ->
       y = fst (List.hd baselines) && count=1) baselines);
  ignore (Lui_app.dispose app);
  print_endline "native editor logical line reflow: OK")

let () = with_test_entry (fun () ->
  let failures = ref [] in
  let expect message condition = if not condition then failures := message :: !failures in
  List.iter (fun source ->
    let store = Lui_store.create () in
    let backend = {backend_profile=profile MacOS GenericHost;
      apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
    let registry = Lui_extension.registry () in
    Logseq_editor.register registry;
    let model = Edit_model.select (Edit_model.create source)
        ~anchor:(String.length source) ~focus:(String.length source) in
    let app = Lui_app.create_with_extensions backend registry model (fun _ next -> next)
        (fun context model _ ->
          let frame = Signal.state context.Lui_ui.ui_scheduler Edit_input.empty_frame in
          Edit_view.view ~model ~frame:(Signal.value frame) ~block_id:"caret-end"
            ~on_input:(fun _ -> ()) ~cls:"") in
    ignore (Lui_app.start app); ignore (Lui_app.flush app);
    let layout = Lui_layout.create () in
    let scene = Lui_scene.create
        ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:64 ~h:64)
        ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:64 ~h:64) in
    let current_scale = ref 2. in
    let engine = Text_engine.create ~scene:(fun () -> scene)
        ~scale:(fun () -> !current_scale) ~store:(fun () -> store) in
    let rect_of id = Option.get (Lui_layout.rect layout id) in
    let env : Host_requests.env =
      {store; ui=Lui_window.Ui.create (); rects=Lui_window.Rects.create (); rect_of;
       scale=(fun () -> !current_scale); measure=Text_engine.measure_text engine;
       image_size_of = (fun _ -> None);
       text_flow=(fun _ -> None);text_layout=(fun id text -> Text_engine.text_layout engine id (rect_of id) text);
       apply_batch=(fun _ -> ()); apply_actions=(fun _ -> ()); set_ime_rect=(fun _ -> ());
       focused_text_input=(fun _ -> ()); repaint=(fun () -> ());
       toggle_native_performance=(fun () -> failwith "Unexpected native performance toggle")} in
    List.iter (fun (scale,width) ->
      current_scale := scale;
      Lui_layout.sync ~scale ~width ~height:1600.
        ~measure:(fun id text width _ -> Some (Text_engine.measure_text ~width engine id text))
        layout store;
      let ctx = Option.get (Host_requests.ed_ctx env "caret-end") in
      let last = Array.length ctx.nodes - 1 in
      let previous = last - 1 in
      let content_end = previous >= 0 &&
        let lo,hi = ctx.runs.(previous) in
        hi = String.length source && hi > lo in
      if content_end then begin
        let node = ctx.nodes.(previous) in
        let text = Option.get (Lui_store.string_prop store node "text") in
        let shaped,x0,y0 = env.text_layout node text in
        let expected = Lui_text.caret_rect shaped (String.length text) in
        let x,y,h = Host_requests.caret_rect env ctx (String.length source) in
        expect "Native line-end caret must follow the final visual glyph, not the landing span"
          (abs_float (x -. (x0 +. expected.rx *. scale -. ctx.ox)) < 0.01
           && abs_float (y -. (y0 +. expected.ry *. scale -. ctx.oy)) < 0.01
           && abs_float (h -. expected.rh *. scale) < 0.01)
      end else begin
        let x,y,h = Host_requests.caret_rect env ctx (String.length source) in
        let pad = rect_of ctx.nodes.(last) in
        expect "An empty logical line keeps its own caret landing position"
          (h > 0. && abs_float (x -. (pad.x -. ctx.ox)) < 0.01
           && y >= pad.y -. ctx.oy)
      end) [2.,320.; 1.,320.; 2.,1200.; 2.,320.];
    ignore (Lui_app.dispose app))
    [String.concat " " (List.init 12 (fun _ -> "wrapped editor text"));
     "plain **bold** tail"; "plain [[Page]]"; "你好，编辑器。你好，光标。你好，换行。";
     ""; "first line\n"; "first line\n\n"];
  List.iter prerr_endline (List.rev !failures);
  check "Native editor line-end caret geometry" (!failures = []);
  print_endline "native editor line-end caret geometry: OK")

let () = with_test_entry (fun () ->
  let store = Lui_store.create () in
  let backend = {backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let previous_flush = !Runtime.app_flush in
  let app = Lui_app.create backend () (fun () () -> ())
      (fun context _ _ ->
        let state value = Signal.state context.Lui_ui.ui_scheduler value in
        let st : Sidebar_state.t =
          {favorites=state [];home_page=state None;favorite_drop=state None; recents=state []; nav_checked=state [];
           nav_tag_uuids=state []; items=state []; block_sources=Hashtbl.create 8;
           open_menu=state ""; groups_collapsed=state [];
           left_width=state 246.; right_fraction=state 0.3; viewport_w=state 1440.;
           restored_repo=ref None;restoring=ref true;history_repo=ref None;history_state=ref None} in
        Left_sidebar_view.content_group st ~key:"native-recent" ~class_:"recent"
          ~label:"Recent" ~empty_label:"No recent pages yet"
          ~items_sig:(Signal.value st.recents)
          ~li_class:"recent-item" ~ul_class:"" ~always_bd:true ~recent:true) in
  ignore (Lui_app.start app); ignore (Lui_app.flush app);
  Runtime.app_flush := (fun () -> ignore (Lui_app.flush app));
  let has_class id name =
    match Lui_store.string_prop store id "style-class" with
    | Some value -> List.mem name (String.split_on_char ' ' value)
    | None -> false in
  let body () = List.exists (fun id -> has_class id "bd") (Lui_store.preorder store) in
  let header = List.find (fun id -> has_class id "hd") (Lui_store.preorder store) in
  let label = List.find (fun id -> has_class id "wrap-th") (Lui_store.preorder store) in
  let failures = ref [] in
  let expect message value = if not value then failures := message :: !failures in
  expect "An empty expanded Recent retains its list body" (body ());
  expect "Sidebar group labels match the reference opacity"
    (Lui_store.float_prop store label "opacity" = Some 0.75);
  for _ = 1 to 2 do
    ignore (Lui_app.dispatch_event app (Press header)); ignore (Lui_app.flush app);
    expect "Collapsed native sidebar groups must remove their content" (not (body ()));
    expect "Collapsing a sidebar group must retain its header" (Lui_store.mem store header);
    ignore (Lui_app.dispatch_event app (Press header)); ignore (Lui_app.flush app);
    expect "Reopening a native sidebar group restores its content" (body ())
  done;
  Runtime.app_flush := previous_flush;
  ignore (Lui_app.dispose app);
  List.iter prerr_endline (List.rev !failures);
  check "Native sidebar group collapse and style" (!failures = []);
  print_endline "native sidebar group collapse and style: OK")

let () = with_test_entry (fun () ->
  let store = Lui_store.create () in
  let backend = {backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let app = Lui_app.create backend Model.initial (fun model _ -> model)
      (fun context _ _ ->
        Left_sidebar_view.nav_link ~sched:context.Lui_ui.ui_scheduler
          ~key:"resize-nav" ~class_:"test-nav" ~active:false ~title:"Flashcards"
          ~icon_name:"cards" ~on_click:(fun () -> ()) ()) in
  ignore (Lui_app.start app);
  ignore (Lui_app.flush app);
  let label = List.find (fun id -> Lui_store.string_prop store id "text" = Some "Flashcards")
      (Lui_store.preorder store) in
  let scene = Lui_scene.create
      ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:64 ~h:64)
      ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:64 ~h:64) in
  let engine = Text_engine.create ~scene:(fun () -> scene) ~scale:(fun () -> 2.)
      ~store:(fun () -> store) in
  let layout,_,_ = Text_engine.text_layout engine label (Lui_scene.rect 0. 0. 30. 64.) "Flashcards" in
  check "Narrow sidebar navigation wraps outside its fixed-height row"
    (Array.length layout.Lui_text.lay_lines = 1);
  ignore (Lui_app.dispose app);
  print_endline "native navigation resize: OK")

let () =
  with_test_entry (fun () ->
      let store = Lui_store.create ()
      and outer_end = ref 0
      and inner_end = ref 0 in
      let old_parent = !Platform.dom_parent_of in
      let backend =
        {
          backend_profile = profile MacOS GenericHost;
          apply_batch =
            (fun batch ->
              Lui_store.apply_batch store batch;
              true);
        }
      in
      let registry = Lui_extension.registry () in
      Logseq_el.register_all registry;Logseq_katex.register registry;
      Logseq_codemirror.register registry;
      let app =
        Lui_app.create_with_extensions backend registry Model.initial
          (fun model _ -> model)
          (fun _ _ _ ->
            Virt_list.list ~initial_rows:1
              ~estimate_size:(fun _ -> 800.)
              ~on_end:(fun () -> incr outer_end)
              ~key_of:Fun.id
              ~render:(fun _ ->
                Virt_list.list ~initial_rows:2
                  ~estimate_size:(fun _ -> 40.)
                  ~on_end:(fun () -> incr inner_end)
                  ~key_of:Fun.id
                  ~render:(fun name ->
                    Lui_elements.column ~height:40
                      [ Lui_elements.text ~value:name [] ])
                  [| "first"; "second" |])
              [| "day" |])
      in
      Fun.protect
        ~finally:(fun () ->
          ignore (Lui_app.dispose app);
          Platform.dom_parent_of := old_parent)
        (fun () ->
          Platform.dom_parent_of := Lui_store.parent store;
          ignore (Lui_app.start app);
          ignore (Lui_app.flush app);
          let marker key =
            List.find
              (fun id ->
                Lui_store.string_prop store id "attrs"
                = Some ("{\"data-lazy-mount\":\"" ^ key ^ "\"}"))
              (Lui_store.preorder store)
          in
          let day = marker "day"
          and first = marker "first"
          and second = marker "second" in
          let mounted id = Lui_store.children store id <> [] in
          let emit name id =
            Platform.emit_event name
              (Js.Json.JObject
                 [
                   ("nodeId", Js.Json.JNumber (float id));
                   ("height", Js.Json.JNumber 40.);
                 ]);
            ignore (Lui_app.flush app)
          in
          let errors = ref [] in
          let expect message condition =
            if not condition then errors := message :: !errors
          in
          emit "lazy-unmount" first;
          expect
            "A child row leaving the viewport disposed its entire journal day"
            (mounted day && Lui_store.mem store second && mounted second);
          expect "A child row overwrote its ancestor's measured height"
            (Lui_store.string_prop store day "height" = Some "auto");
          if mounted day then begin
            expect "The offscreen child row remained mounted"
              (not (mounted first));
            emit "lazy-mount" first;
            expect "The child row failed to remount independently"
              (mounted first);
            let inner_list = Option.get (Lui_store.parent store first) in
            let rec list_container id =
              match Lui_store.string_prop store id "events" with
              | Some events when Platform.event_listed events "virt-end" -> id
              | _ -> list_container (Option.get (Lui_store.parent store id))
            in
            emit "virt-end" (list_container inner_list);
            expect "Nested pagination also loaded its parent list"
              (!inner_end = 1 && !outer_end = 0)
          end;
          List.iter prerr_endline (List.rev !errors);
          check "Native viewport notifications must target their owning row"
            (!errors = [])));
  print_endline "native nested viewport event ownership: OK"

let lazy_row_extent mode = Native_embed.with_entry_lock (fun () ->
  let store = Lui_store.create () in
  let rendered = ref 0 and last_resource = ref None in
  let backend = {backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let registry = Lui_extension.registry () in
  Logseq_el.register_all registry;Logseq_katex.register registry;
  Logseq_codemirror.register registry;
  let app = Lui_app.create_with_extensions backend registry Model.initial (fun model _ -> model)
    (fun context _ _ ->
      let render _ = Lui_elements.scoped (fun context ->
        incr rendered;
        let resource = ref (String.make 4096 'x') and weak = Weak.create 1 in
        Weak.set weak 0 (Some resource); last_resource := Some weak;
        (Logseq_el.el ~events:"resource-check"
          ~on_dom_event:(fun _ _ -> ignore (Sys.opaque_identity resource))
          [Lui_elements.column ~height:40
            [Lui_elements.text ~value:"row" []; Lui_elements.box ~height:12 []]])) in
      if mode=2 then Lazy_children.lazy_rows ~active_key:None
        ~key:(fun id -> "extent-row-" ^ string_of_int id) ~cmp:String.compare
        ~mount:(fun _ -> render 0) ~estimate_height:(fun _ -> 64.)
        (Signal.constant context.Lui_ui.ui_scheduler (List.init 10 Fun.id))
      else if mode=3 then Lui_elements.column (List.init 10 (fun id ->
        Lazy_children.lazy_children ~key:(string_of_int id)
          ~uuid:("extent-children-" ^ string_of_int id) ~min_height:64.
          ~render:(fun () -> render 0)))
      else if mode=1 then Virt_list.rows_sig ~initial_rows:3 ~estimate_size:(fun _ -> 64.)
        ~key:string_of_int ~cmp:String.compare ~mount:(fun _ -> render 0)
        (Signal.constant context.Lui_ui.ui_scheduler (List.init 10 Fun.id))
      else Virt_list.list ~initial_rows:3 ~estimate_size:(fun _ -> 64.)
        ~key_of:string_of_int ~render (Array.init 10 Fun.id)) in
  ignore (Lui_app.start app); ignore (Lui_app.flush app);
  check "Lazy list must initially render only its warmup rows" (!rendered=(if mode>=2 then 0 else 3));
  let layout = Lui_layout.create () in
  Lui_layout.sync ~width:800. ~height:600. layout store;
  let markers = List.filter (fun id ->
    match Lui_store.string_prop store id "attrs" with
    | Some attrs -> Host_interaction.has_attribute attrs "data-lazy-mount"
    | None -> false) (Lui_store.preorder store) in
  let markers = List.filter (fun id ->
    (Option.get (Lui_layout.rect layout id)).h=64.) markers in
  check "All deferred rows must retain their estimated scroll extent"
    (List.length markers=(if mode>=2 then 10 else 7) && List.for_all (fun id ->
      match Lui_layout.rect layout id with Some rect -> rect.h=64. | None -> false) markers);
  let last = List.hd (List.rev markers) in
  check "Offscreen lazy rows must not collapse into the first viewport"
    ((Option.get (Lui_layout.rect layout last)).y >= 504.);
  let first = List.hd markers in
  Platform.emit_event "lazy-mount" (Js.Json.JObject ["nodeId",Js.Json.JNumber (float first)]);
  ignore (Lui_app.flush app);
  Lui_layout.sync ~width:800. ~height:600. layout store;
  check "Lazy mount must replace its estimate with the actual row height"
    (!rendered=(if mode>=2 then 1 else 4) && (Option.get (Lui_layout.rect layout first)).h=40.);
  let mounted_nodes = Lui_store.node_count store in
  let released = Option.get !last_resource in
  Platform.emit_event "lazy-unmount" (Js.Json.JObject
    ["nodeId",Js.Json.JNumber (float first); "height",Js.Json.JNumber 40.]);
  ignore (Lui_app.flush app);
  Lui_layout.sync ~width:800. ~height:600. layout store;
  check "Offscreen lazy rows must unmount content while preserving their measured extent"
    (Lui_store.node_count store < mounted_nodes
     && (Option.get (Lui_layout.rect layout first)).h=40.);
  Gc.full_major ();
  check "Leaving the viewport must release row-owned resources" (not (Weak.check released 0));
  Platform.emit_event "lazy-mount" (Js.Json.JObject ["nodeId",Js.Json.JNumber (float first)]);
  ignore (Lui_app.flush app);
  check "Returning to a row must remount its content"
    (!rendered=(if mode>=2 then 2 else 5));
  Gc.full_major ();
  let before = (Gc.stat ()).Gc.live_words in
  for _ = 1 to 100 do
    Platform.emit_event "lazy-unmount" (Js.Json.JObject
      ["nodeId",Js.Json.JNumber (float first); "height",Js.Json.JNumber 40.]);
    ignore (Lui_app.flush app);
    Platform.emit_event "lazy-mount" (Js.Json.JObject ["nodeId",Js.Json.JNumber (float first)]);
    ignore (Lui_app.flush app)
  done;
  Gc.full_major ();
  let retained_bytes = ((Gc.stat ()).Gc.live_words - before) * (Sys.word_size / 8) in
  Printf.printf "lazy mode=%d retained_bytes_after_100_cycles=%d\n%!" mode retained_bytes;
  check "Repeated viewport crossings must not retain unmounted UI trees" (retained_bytes < 1048576);
  ignore (Lui_app.dispose app))

let () = with_test_entry (fun () ->
  let mount_dispose () =
    let weak = Weak.create 1 in
    let resource = ref (String.make 1024 'x') in
    Weak.set weak 0 (Some resource);
    let store = Lui_store.create () in
    let backend = {backend_profile=profile MacOS GenericHost;
      apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
    let registry = Lui_extension.registry () in
    Logseq_el.register_all registry;Logseq_katex.register registry; Logseq_codemirror.register registry;
    let app = Lui_app.create_with_extensions backend registry Model.initial (fun model _ -> model)
      (fun _ _ _ -> Logseq_el.el ~events:"lazy-mount"
        ~on_dom_event:(fun _ _ -> ignore (Sys.opaque_identity resource)) []) in
    ignore (Lui_app.start app); ignore (Lui_app.flush app);
    check "Mounted event handler must retain its resources" (Weak.check weak 0);
    ignore (Lui_app.dispose app);
    weak in
  let weak = mount_dispose () in
  Gc.full_major ();
  check "Disposed native event handlers retain their captured UI resources"
    (not (Weak.check weak 0));
  print_endline "native DOM handler disposal: OK")

let () = with_test_entry (fun () ->
  let store = Lui_store.create () in
  let backend = {backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let registry = Lui_extension.registry () in
  Logseq_el.register_all registry;Logseq_katex.register registry; Logseq_codemirror.register registry; Logseq_editor.register registry;
  let app = Lui_app.create_with_extensions backend registry Model.initial (fun model _ -> model)
    (fun context _ _ -> Page.journals_view_ms
      (Signal.constant context.Lui_ui.ui_scheduler Model.initial)) in
  ignore (Lui_app.start app); ignore (Lui_app.flush app);
  check "Empty journals must mount the current flat outliner and its empty state"
    (List.exists (fun id -> Lui_store.string_prop store id "accessibility-identifier" = Some "journals")
      (Lui_store.preorder store)
     && List.exists (fun id -> Lui_store.string_prop store id "style-class" = Some "journal-item-placeholder")
      (Lui_store.preorder store));
  ignore (Lui_app.dispose app);
  print_endline "native empty journals projection: OK")

let () = with_test_entry (fun () ->
  let module W = Wire in
  let days = List.init 9 (fun i ->
    W.Map [W.kw "block/uuid", W.Uuid ("day-" ^ string_of_int i);
           W.kw "block/title", W.String ("Day " ^ string_of_int i)]) in
  let journals = List.mapi (fun i day ->
    let page = Option.get (Decode.page_of_route_info day) in
    {page with Model.page_outline_pending = i = 5}) days in
  let old_model = !Runtime.read_model and old_worker = !Runtime.worker
  and old_send = !Runtime.app_send and old_flush = !Runtime.app_flush
  and old_journals = !Runtime.current_journals and old_generation = !Runtime.load_gen
  and old_more = !Router.journals_has_more in
  Fun.protect ~finally:(fun () ->
    Runtime.read_model := old_model; Runtime.worker := old_worker;
    Runtime.app_send := old_send; Runtime.app_flush := old_flush;
    Runtime.current_journals := old_journals; Runtime.load_gen := old_generation;
    Router.journals_has_more := old_more) (fun () ->
    let scheduler = Signal.scheduler () in
    Editor_state.st := Some (Signal.state scheduler Editor_state.initial);
    let model = ref {Model.initial with repo=Some "journal-refresh"; route=Model.Journals;
      journals; journals_status=Model.Journal_loaded} in
    Runtime.read_model := (fun () -> !model);
    Runtime.current_journals := journals;
    Runtime.app_send := (fun action -> model := Update.apply !model action; true);
    Runtime.app_flush := (fun () -> Signal.stabilize scheduler);
    let fetched = ref [] in
    Runtime.worker := Some {
      Worker_client.invoke_fn = (fun name args ->
        Js.Promise.resolve (match name, args with
          | "thread-api/get-latest-journals", [_; W.Int count] -> W.Array (List.take count days)
          | "thread-api/get-page-blocks-tree", [_; page; _] ->
              fetched := page :: !fetched; W.Array []
          | _ -> failwith ("Unexpected journal refresh request: " ^ name)));
      on_message=(fun _ _ -> ()); dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
    let result = Router.load_journals_owned (Option.get (Runtime.capture_reload_origin ())) in
    Host.drain ();
    check "Refreshing the current route keeps older journals in the scrolled window"
      (match result.Js.Promise.state with
       | Js.Promise.Resolved (Runtime.Reload_published _) -> (!model).journals = journals
       | _ -> false);
    check "Refreshing a journal window leaves unvisited summaries lazy"
      (List.length !fetched = 8 && not (List.mem (W.Uuid "day-5") !fetched))))

let () = with_test_entry (fun () ->
  let mount_dispose () =
    let weak = Weak.create 1 in
    let store = Lui_store.create () in
    let backend = {backend_profile=profile MacOS GenericHost;
      apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
    let registry = Lui_extension.registry () in
    Logseq_el.register_all registry;Logseq_katex.register registry; Logseq_codemirror.register registry;
    let app = Lui_app.create_with_extensions backend registry Model.initial (fun model _ -> model)
      (fun context _ _ ->
        Weak.set weak 0 (Some context.Lui_ui.ui_scheduler);
        Lazy_children.lazy_rows ~active_key:None ~key:(fun id -> "dispose-row-" ^ string_of_int id)
          ~cmp:String.compare ~estimate_height:(fun _ -> 64.)
          ~mount:(fun _ -> Lui_elements.column ~height:40 [])
          (Signal.constant context.Lui_ui.ui_scheduler [1;2])) in
    ignore (Lui_app.start app); ignore (Lui_app.flush app);
    check "Mounted lazy rows must retain their scheduler" (Weak.check weak 0);
    ignore (Lui_app.dispose app); weak in
  let weak = mount_dispose () in
  Gc.full_major ();
  check "Lazy row latches retain a disposed app scheduler" (not (Weak.check weak 0));
  print_endline "native lazy row disposal: OK")

let () = with_test_entry (fun () ->
  let store = Lui_store.create () in
  let backend =
    { backend_profile = profile MacOS GenericHost
    ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) }
  in
  let registry = Lui_extension.registry () in
  Logseq_el.register_all registry;
  Logseq_katex.register registry;
  Logseq_codemirror.register registry;
  Logseq_editor.register registry;
  let app =
    Lui_app.create_with_extensions backend registry () (fun () () -> ())
      (fun _ _ _ -> Render.content "### Mixed **heading**")
  in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
    ignore (Lui_app.start app);
    ignore (Lui_app.flush app);
    let weight text =
      let id =
        List.find_opt (fun id -> Lui_store.string_prop store id "text" = Some text)
          (Lui_store.preorder store)
      in
      Option.bind id (Text_engine.inherited_weight store)
    in
    check "Native Markdown headings resolve bolder from the heading's weight"
      (weight "Mixed " = Some 600 && weight "heading" = Some 900));
  print_endline "native formatted heading weight: OK")

let () = with_test_entry (fun () ->
  let store = Lui_store.create () in
  let backend =
    { backend_profile = profile MacOS GenericHost
    ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) }
  in
  let registry = Lui_extension.registry () in
  Logseq_el.register_all registry;
  Logseq_katex.register registry;
  Logseq_codemirror.register registry;
  Logseq_editor.register registry;
  let app =
    Lui_app.create_with_extensions backend registry () (fun () () -> ())
      (fun _ _ _ ->
        Lui_elements.column
          [ Render.content "First line\nSecond line"
          ; Render.content "### Markdown heading\nMarkdown body"
          ; Render.content ~heading:2 "Property heading\nProperty body"
          ; Render.content "Before break\n**Bold after break**"
          ; Render.content "### **Bold heading\nBold continuation**"
          ; Render.content "Prose before code\n~~~text\n**Literal code**\n~~~"
          ; Render.content "### <del>Struck heading\nStruck continuation</del>"
          ; Render.content ~heading:2 "<mark>Marked heading\nMarked continuation</mark>" ])
  in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
    ignore (Lui_app.start app);
    ignore (Lui_app.flush app);
    let node text =
      List.find_opt (fun id -> Lui_store.string_prop store id "text" = Some text)
        (Lui_store.preorder store)
    in
    let layout = Lui_layout.create () in
    Lui_layout.sync ~scale:1. ~width:800. ~height:600.
      ~measure:(fun _ text _ _ ->
        let lines = String.split_on_char '\n' text in
        let longest = List.fold_left (fun acc line -> max acc (String.length line)) 0 lines in
        Some (float_of_int longest *. 8., float_of_int (List.length lines) *. 24.))
      layout store;
    let rect id = Lui_layout.rect layout id in
    let below first second weight =
      match node first, node second with
      | Some first, Some second ->
          (match rect first, rect second with
           | Some a, Some b ->
               b.Lui_scene.y >= a.Lui_scene.y +. a.Lui_scene.h -. 0.01
               && Text_engine.inherited_weight store second = weight
           | _ -> false)
      | _ -> false
    in
    check "A native plain title keeps the newline in one text value"
      (Option.is_some (node "First line\nSecond line"));
    check "A native title lays out formatted text below a hard break"
      (below "Before break" "Bold after break" (Some 700));
    List.iter (fun (heading, body) ->
      check "Only the first line of a native heading uses heading typography"
        (Option.bind (node heading) (Text_engine.inherited_weight store) = Some 600
         && below heading body None))
      [ "Markdown heading", "Markdown body"; "Property heading", "Property body" ];
    check "Emphasis that spans a heading break retains formatting on both lines"
      (Option.bind (node "Bold heading") (Text_engine.inherited_weight store) = Some 900
       && below "Bold heading" "Bold continuation" (Some 700));
    check "A tilde fence after prose preserves the literal code"
      (Option.is_some (node "**Literal code**\n"));
    check "HTML strike around a heading break retains body layout and formatting"
      (below "Struck heading" "Struck continuation" None
       && Option.bind (node "Struck continuation")
            (fun id -> Text_engine.inherited_str store id "text-decoration")
          = Some "line-through");
    check "HTML highlight around a heading break retains body layout and formatting"
      (below "Marked heading" "Marked continuation" None
       && Option.bind (node "Marked continuation")
            (fun id -> Text_engine.inherited_str store id "background")
          = Some "var(--ls-page-mark-bg-color,#fef3ac)"));
  print_endline "native multiline title text: OK")

let () = with_test_entry (fun () ->
  let store = Lui_store.create () in
  let backend = {backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let registry = Lui_extension.registry () in
  Logseq_el.register_all registry;
  Logseq_katex.register registry; Logseq_codemirror.register registry;
  Logseq_editor.register registry;
  let app = Lui_app.create_with_extensions backend registry () (fun () () -> ())
    (fun _ _ _ -> Lui_elements.column ~cross:`stretch (Render.title
      "| ID | Trigger | Outcome |\n| --- | --- | --- |\n| L1 | Start the `worker` before requesting data | The first request completes |\n| L2 | Restart | The next request completes |")) in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
    ignore (Lui_app.start app); ignore (Lui_app.flush app);
    let scale = 2. in
    let atlas bpp = Lui_scene.Atlas.create ~bpp ~w:1 ~h:1 in
    let scene = Lui_scene.create ~mask_atlas:(atlas 1) ~color_atlas:(atlas 4) in
    let engine = Text_engine.create ~scene:(fun () -> scene)
      ~scale:(fun () -> scale) ~store:(fun () -> store) in
    let layout = Lui_layout.create () in
    Lui_layout.sync ~scale ~width:900. ~height:700.
      ~text_flow:(Text_engine.text_flow engine)
      ~measure:(fun id text width _ -> Some (Text_engine.measure_text engine id text
        ~width:(Host_interaction.measure_width width))) layout store;
    let paragraph prefix =
      List.find_map (fun id ->
        if Lui_store.kind store id = "paragraph" then
          let rect = Option.get (Lui_layout.rect layout id) in
          Option.bind (Text_engine.flow_surface engine id rect) (fun flow ->
            if String.starts_with ~prefix flow.surface_layout.lay_text
            then Some (rect, flow.surface_layout) else None)
        else None) (Lui_store.preorder store)
      |> function Some cell -> cell | None -> failwith ("Missing Markdown table cell " ^ prefix) in
    List.iter (fun (header, first, second) ->
      let a, _ = paragraph header and b, _ = paragraph first and c, _ = paragraph second in
      check "Markdown table cells share the header column edges"
        (a.x = b.x && b.x = c.x && a.w = b.w && b.w = c.w))
      ["ID", "L1", "L2"; "Trigger", "Start", "Restart";
       "Outcome", "The first", "The next"];
    let _, first_id = paragraph "L1" and _, second_id = paragraph "L2"
    and _, trigger = paragraph "Start" in
    check "Short identifiers stay on one line and code stays in the cell text flow"
      (Array.length first_id.lay_lines = 1 && Array.length second_id.lay_lines = 1
       && String.ends_with
        ~suffix:" before requesting data" trigger.lay_text
       && Str_util.contains trigger.lay_text "worker")))

let () = with_test_entry (fun () ->
  let store = Lui_store.create () in
  let backend = {backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let registry = Lui_extension.registry () in
  Logseq_el.register_all registry; Logseq_katex.register registry;
  Logseq_codemirror.register registry; Logseq_editor.register registry;
  let page = "Pasted link" in
  let model = {Model.initial with Model.repo = Some "native-wrapping-tag-fixture"} in
  let previous_read_model = !Runtime.read_model
  and previous_model_source = !Runtime.model_source in
  Runtime.read_model := (fun () -> model);
  Properties_state.prime_empty_block_areas ["short-title"; "long-title"; "rich-title"];
  Render_inline.prime_ref_metas [page, "33333333-3333-4333-8333-333333333333"];
  let tagged uuid title =
    let block = Model.empty_block ~uuid ~title ~is_page:false in
    {block with block_tags=["Bug"]; block_tag_uuids=["bug"]; block_tag_idents=[""];
      block_tag_db_ids=[77]} in
  let long = String.concat " " (List.init 10 (fun _ -> "Navigating left in a pasted link")) in
  let app = Lui_app.create_with_extensions backend registry model (fun model _ -> model)
    (fun context models _ ->
      Editor_state.ensure context;
      Runtime.model_source := Some models;
      Lui_elements.column ~cross:`stretch
        [ Tree.block_row (tagged "short-title" "Short")
        ; Tree.block_row (tagged "long-title" ("Issue: " ^ long))
        ; Tree.block_row_sig ~flat:true (Signal.constant context.Lui_ui.ui_scheduler
            (tagged "rich-title" ("Issue: [[" ^ page ^ "]] " ^ long))) ]) in
  Fun.protect ~finally:(fun () ->
    ignore (Lui_app.dispose app);
    Runtime.read_model := previous_read_model;
    Runtime.model_source := previous_model_source;
    Render_inline.invalidate_pull_caches ()) (fun () ->
    ignore (Lui_app.start app); ignore (Lui_app.flush app);
    List.iter (fun scale ->
      let engine = Text_engine.create ~scene:(fun () -> failwith "Unexpected paint")
        ~scale:(fun () -> scale) ~store:(fun () -> store) in
      let layout = Lui_layout.create () in
      Lui_layout.sync ~scale ~width:(720. *. scale) ~height:(600. *. scale)
        ~text_flow:(Text_engine.text_flow engine)
        ~measure:(fun id text width _ -> Some (Text_engine.measure_text engine id text
          ~width:(Host_interaction.measure_width width))) layout store;
      let tags = Lui_store.preorder store |> List.filter_map (fun id ->
        if Lui_store.string_prop store id "text" = Some "Bug" then Lui_layout.rect layout id
        else None) in
      (match tags with
       | [a; b; c] ->
         check "A wrapping title leaves its tag the same width and position as a short title"
           (a.w > 0. && a.w = b.w && a.x = b.x);
         check "A flat rich title leaves its tag the same width and position as a plain title"
           (a.w = c.w && a.x = c.x)
       | _ -> check "Plain and flat rich titles each display their tag" false);
      check "A flat rich title displays its wrapped named page reference"
        (List.exists (fun id ->
           Text_engine.is_flow_root store id
           && (match Option.bind (Lui_layout.rect layout id) (Text_engine.flow_surface engine id) with
               | Some flow ->
                 Str_util.contains flow.surface_layout.lay_text page
                 && Array.length flow.surface_layout.lay_lines > 1
               | None -> false))
           (Lui_store.preorder store))) [1.; 2.]))

let () = with_test_entry (fun () ->
  let old_state = !Editor_state.st and old_fields = !Editor_state.field_sigs_opt in
  Fun.protect ~finally:(fun () ->
    Editor_state.st := old_state; Editor_state.field_sigs_opt := old_fields) (fun () ->
    let errors = ref [] in
    let expect message condition = if not condition then errors := message :: !errors in
    List.iter (fun static -> List.iter (fun (heading, ordered) ->
      reset_view_state ();
      let store = Lui_store.create () in
      let backend = {backend_profile=profile MacOS GenericHost;
        apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
      let registry = Lui_extension.registry () in
      Logseq_el.register_all registry;Logseq_katex.register registry; Logseq_codemirror.register registry;
      Logseq_editor.register registry;
      Properties_state.prime_empty_block_areas ["guide-parent"; "guide-child"; "guide-second"];
      let child = Model.empty_block ~uuid:"guide-child" ~title:"Child" ~is_page:false in
      let block = {(Model.empty_block ~uuid:"guide-parent" ~title:"Parent" ~is_page:false)
        with Model.block_children=[child;{child with block_uuid=Some "guide-second"}];
             block_heading=heading;
             block_order_list=(if ordered then Some "number" else None);
             block_order_index=(if ordered then Some 1 else None)} in
      let block_state = ref None in
      let app = Lui_app.create_with_extensions backend registry Model.initial (fun model _ -> model)
        (fun context _ _ ->
          Editor_state.ensure context;
          if static then
            Tree.block_row_static ~collapse_scope:"native-test"
              ~persist_collapse:false block
          else
            let state = Signal.state context.Lui_ui.ui_scheduler
              {block with block_heading=None;block_order_list=None;block_order_index=None} in
            block_state := Some state;
            Tree.block_row_sig ~virtualize:false (Signal.value state)) in
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        ignore (Lui_app.start app); ignore (Lui_app.flush app);
        let find cls = List.find_opt (fun id ->
          match Lui_store.string_prop store id "style-class" with
          | Some value -> List.mem cls (String.split_on_char ' ' value)
          | None -> false) (Lui_store.preorder store) in
        let original_guide = find "block-children-indent-guide" in
        Option.iter (fun state -> Signal.set state block; ignore (Lui_app.flush app)) !block_state;
        expect "Changing the parent chrome must preserve the mounted child guide"
          (find "block-children-indent-guide" = original_guide);
        match find "block-children-indent-guide" with
        | None -> expect "Every editable and reference child list must paint an indent guide" false
        | Some guide ->
          let dot = List.find (fun id -> Lui_store.string_prop store id "accessibility-identifier"=
            Some "dot-guide-parent") (Lui_store.preorder store) in
          let layout = Lui_layout.create () in
          List.iter (fun scale -> List.iter (fun width ->
            Lui_layout.sync ~scale ~width:(width *. scale) ~height:(600. *. scale) layout store;
            let g = Option.get (Lui_layout.rect layout guide)
            and d = Option.get (Lui_layout.rect layout dot) in
            let label = Printf.sprintf "Guide static=%b heading=%d ordered=%b scale=%.0f width=%.0f"
              static (Option.value heading ~default:0) ordered scale width in
            Printf.printf "%s guide=(%.1f,%.1f %.1fx%.1f) bullet=(%.1f,%.1f %.1fx%.1f)\n%!"
              label g.x g.y g.w g.h d.x d.y d.w d.h;
            expect (label ^ " has no visible vertical extent") (g.w > 0. && g.h >= 32. *. scale);
            expect (label ^ " is not aligned with the parent bullet")
              (abs_float ((g.x +. g.w /. 2.) -. (d.x +. d.w /. 2.)) <= 0.5);
            expect (label ^ " has no theme-aware paint")
              (Lui_store.string_prop store guide "background"=
                Some "var(--lx-gray-04-alpha, var(--ls-guideline-color))")) [320.;800.]) [1.;2.])
      ) ([None,false;None,true] @ List.init 6 (fun i -> Some (i+1),false))) [false;true];
    List.iter prerr_endline (List.rev !errors);
    check "Shared child guide geometry" (!errors=[])));
  print_endline "native shared child guide geometry: OK"

let () = with_test_entry (fun () ->
  let store = Lui_store.create () in
  let backend = {backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let registry = Lui_extension.registry () in
  Logseq_el.register_all registry; Logseq_katex.register registry;
  Logseq_codemirror.register registry; Logseq_editor.register registry;
  let module P = Outliner_projection in
  let child = Model.empty_block ~uuid:"flat-child" ~title:"Child" ~is_page:false in
  let parent = Model.empty_block ~uuid:"flat-parent" ~title:"Parent" ~is_page:false in
  Properties_state.prime_empty_block_areas ["flat-parent"; "flat-child"];
  let row heading =
    P.Block {block={parent with block_heading=heading; block_children=[child]};
      scope="main"; row_key="flat-parent"; header_key="header"; page_uuid=None;
      depth=0; ancestors=[]} in
  let source = ref None in
  let app = Lui_app.create_with_extensions backend registry Model.initial (fun m _ -> m)
    (fun ctx model _ ->
      let state = Outline_viewport_state.create ctx model in
      let signal = Signal.state ctx.Lui_ui.ui_scheduler (row None) in
      source := Some signal;
      let threading, active_chain = Tree.threading_inputs ctx.ui_scheduler in
      Flat_outliner.block_row ~state ~library:false ~threading ~active_chain
        ~source:(Signal.value signal)) in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
    ignore (Lui_app.start app);
    List.iter (fun heading ->
      Signal.set (Option.get !source) (row heading);
      ignore (Lui_app.flush app);
      let layout = Lui_layout.create () in
      Lui_layout.sync ~scale:2. ~width:1200. ~height:600. layout store;
      let rect prop value =
        let id = List.find (fun id -> Lui_store.prop store id prop = Some value)
          (Lui_store.preorder store) in
        Option.get (Lui_layout.rect layout id) in
      let dot = rect "style-class" (StringValue "bullet")
      and connector = rect "background"
        (StringValue "var(--lx-gray-04-alpha, var(--ls-guideline-color))") in
      check "The parent connector starts inside the bullet and extends below it"
        (connector.y >= dot.y && connector.y <= dot.y +. dot.h
         && connector.y +. connector.h > dot.y +. dot.h))
      [None; Some 1; Some 2; Some 3; None]))

let () = with_test_entry (fun () ->
  let old_state = !Editor_state.st and old_fields = !Editor_state.field_sigs_opt in
  reset_view_state ();
  Fun.protect ~finally:(fun () ->
    Editor_state.st := old_state; Editor_state.field_sigs_opt := old_fields) (fun () ->
    let store = Lui_store.create () and errors = ref [] in
    let expect message condition = if not condition then errors := message :: !errors in
    let backend = {backend_profile=profile MacOS GenericHost;
      apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
    let registry = Lui_extension.registry () in
    Logseq_el.register_all registry;Logseq_katex.register registry; Logseq_codemirror.register registry;
    Logseq_editor.register registry;
    Properties_state.prime_empty_block_areas
      (List.init 54 (fun index -> "nested-" ^ string_of_int index));
    let children = List.init 53 (fun index -> Model.empty_block
      ~uuid:("nested-" ^ string_of_int index) ~title:"nested row" ~is_page:false) in
    let parent_block = {(Model.empty_block ~uuid:"nested-parent" ~title:"parent" ~is_page:false)
      with Model.block_children=children} in
    let parent_state = ref None in
    let app = Lui_app.create_with_extensions backend registry Model.initial (fun model _ -> model)
      (fun context _ _ ->
        Editor_state.ensure context;
        let state = Signal.state context.Lui_ui.ui_scheduler parent_block in
        parent_state := Some state;
        Tree.child_list ~depth:0 ~editable:true ~library:false ~virtualize:false
          "nested-parent" "main" (Signal.value state)) in
    Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
      ignore (Lui_app.start app); ignore (Lui_app.flush app);
      let initial_nodes = Lui_store.node_count store in
      Printf.printf "nested rows initial_nodes=%d\n%!" initial_nodes;
      expect "Nested native rows eagerly mount offscreen content" (initial_nodes < 128);
      let marker uuid = List.find_opt (fun id -> match Lui_store.string_prop store id "attrs" with
        | Some attrs -> Host_interaction.has_attribute attrs uuid
        | None -> false) (Lui_store.preorder store) in
      let mounted uuid = List.exists (fun id ->
        Lui_store.string_prop store id "accessibility-identifier"=Some ("ls-block-" ^ uuid))
        (Lui_store.preorder store) in
      let emit name id = Platform.emit_event name
        (Js.Json.JObject ["nodeId",Js.Json.JNumber (float id); "height",Js.Json.JNumber 32.]) in
      (match marker "nested-0" with
       | None -> expect "Nested native rows have no viewport markers" false
       | Some id ->
         emit "lazy-mount" id; ignore (Lui_app.flush app);
         expect "Entering a nested row did not mount its content" (mounted "nested-0");
         expect "One nested row mounted every sibling" (Lui_store.node_count store < 180);
         emit "lazy-unmount" id; ignore (Lui_app.flush app);
         expect "Leaving a nested row retained its content" (not (mounted "nested-0"));
         emit "lazy-mount" id; ignore (Lui_app.flush app);
         expect "Returning to a nested row lost its content" (mounted "nested-0"));
      let focus uuid =
        Editor_state.set (fun state -> {state with editing=Some
          (Editor_state.mk_editing ~uuid ~buffer:"" ~scope:"main" ~base:"" ())});
        ignore (Lui_app.flush app);
        expect "Offscreen editing target was not mounted" (mounted uuid);
        expect "Offscreen editing target has no native editor"
          (List.exists (fun id -> Lui_store.string_prop store id "block-id"=Some uuid)
            (Lui_store.preorder store)) in
      Editor_state.set (fun state -> {state with editing=Some
        (Editor_state.mk_editing ~uuid:"nested-52" ~buffer:"" ~scope:"right" ~base:"" ())});
      ignore (Lui_app.flush app);
      expect "Editing another pane mounted an offscreen main-pane row" (not (mounted "nested-52"));
      focus "nested-52";
      (match marker "nested-52" with
       | None -> expect "Active nested row lost its viewport marker" false
       | Some id ->
         emit "lazy-unmount" id; ignore (Lui_app.flush app);
         expect "A viewport update disposed the active editor before focus settled"
           (mounted "nested-52"));
      let next = Model.empty_block ~uuid:"nested-53" ~title:"" ~is_page:false in
      Signal.set (Option.get !parent_state) {parent_block with block_children=children@[next]};
      focus "nested-53";
      List.iter prerr_endline (List.rev !errors);
      check "Nested row viewport and editing lifecycle" (!errors=[]))));
  print_endline "native nested row window: OK"

let () = List.iter lazy_row_extent [0;1;2;3];
  print_endline "native lazy row extent: OK"

let warmup_row_disposal mode = Native_embed.with_entry_lock (fun () ->
  let store = Lui_store.create () and rendered = ref 0 in
  let resources = Hashtbl.create 3 in
  let backend = {backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let registry = Lui_extension.registry () in
  Logseq_el.register_all registry;Logseq_katex.register registry;
  Logseq_codemirror.register registry;
  let app = Lui_app.create_with_extensions backend registry Model.initial (fun model _ -> model)
    (fun context _ _ ->
      let render id = Lui_elements.scoped (fun context ->
        incr rendered;
        let resource = ref (String.make 4096 'x') and weak = Weak.create 1 in
        Weak.set weak 0 (Some resource); Hashtbl.replace resources id weak;
        (Logseq_el.el ~events:"resource-check"
          ~on_dom_event:(fun _ _ -> ignore (Sys.opaque_identity resource))
          [Lui_elements.column ~height:40 [Lui_elements.text ~value:"row" []]])) in
      if mode=0 then Virt_list.list ~initial_rows:3 ~estimate_size:(fun _ -> 64.)
        ~key_of:string_of_int ~render (Array.init 10 Fun.id)
      else Virt_list.rows_sig ~initial_rows:3 ~estimate_size:(fun _ -> 64.)
        ~key:string_of_int ~cmp:String.compare
        ~mount:(fun item -> render (Signal.get item))
        (Signal.constant context.Lui_ui.ui_scheduler (List.init 10 Fun.id))) in
  ignore (Lui_app.start app); ignore (Lui_app.flush app);
  check "Warmup rows must render before the first viewport pass" (!rendered=3);
  let markers = List.filter (fun id ->
    match Lui_store.string_prop store id "attrs" with
    | Some attrs -> Host_interaction.has_attribute attrs "data-lazy-mount"
    | None -> false) (Lui_store.preorder store) in
  check "Warmup rows must participate in viewport disposal" (List.length markers=10);
  let first = List.hd markers and mounted_nodes = Lui_store.node_count store in
  check "Mounted warmup rows must expose their automatic height"
    (Lui_store.string_prop store first "height"=Some "auto");
  let layout = Lui_layout.create () in
  Lui_layout.sync ~width:800. ~height:600. layout store;
  List.iteri (fun index id ->
    check "Warmup rows must use content height while deferred rows keep their estimate"
      ((Option.get (Lui_layout.rect layout id)).h=(if index<3 then 40. else 64.))) markers;
  let resource = Hashtbl.find resources 0 in
  Platform.emit_event "lazy-unmount" (Js.Json.JObject
    ["nodeId",Js.Json.JNumber (float first);"height",Js.Json.JNumber 40.]);
  ignore (Lui_app.flush app);
  Gc.full_major ();
  check "Offscreen warmup content must release its nodes and owned resources"
    (Lui_store.node_count store < mounted_nodes && not (Weak.check resource 0));
  Lui_layout.sync ~width:800. ~height:600. layout store;
  check "Warmup disposal must preserve measured scroll extent"
    ((Option.get (Lui_layout.rect layout first)).h=40.);
  Platform.emit_event "lazy-mount" (Js.Json.JObject ["nodeId",Js.Json.JNumber (float first)]);
  ignore (Lui_app.flush app);
  check "Returning to a warmup row must remount its content" (!rendered=4);
  ignore (Lui_app.dispose app))

let () = List.iter warmup_row_disposal [0;1];
  print_endline "native warmup row disposal: OK"

let () = with_test_entry (fun () ->
  let store = Lui_store.create () and mounted = ref 0 in
  let paginated = ref 0 in
  let backend = {backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let registry = Lui_extension.registry () in
  Logseq_el.register_all registry;Logseq_katex.register registry; Logseq_codemirror.register registry;
  let key id = "viewport-batch-" ^ string_of_int id in
  let active_key = ref None in
  let rows = ref None in
  let app = Lui_app.create_with_extensions backend registry Model.initial (fun model _ -> model)
    (fun context _ _ ->
      let active = Signal.state context.Lui_ui.ui_scheduler None in
      let items = Signal.state context.Lui_ui.ui_scheduler (List.init 20 Fun.id) in
      active_key := Some active;
      rows := Some items;
      Lazy_children.lazy_rows ~active_key:(Some (Signal.value active)) ~key ~cmp:String.compare
        ~initial_rows:3 ~on_end:(fun () -> incr paginated) ~estimate_height:(fun _ -> 40.)
        ~mount:(fun _ -> Lui_elements.scoped (fun context -> incr mounted; (Lui_elements.column ~height:40 [])))
        (Signal.value items)) in
  ignore (Lui_app.start app); ignore (Lui_app.flush app);
  check "Only warmup rows should mount before viewport feedback" (!mounted=3);
  let markers = List.filter (fun id -> match Lui_store.string_prop store id "attrs" with
    | Some attrs -> Host_interaction.has_attribute attrs "data-lazy-mount" | None -> false)
    (Lui_store.preorder store) in
  let last = List.nth markers 19 in
  Signal.set (Option.get !active_key) (Some (key 19));
  ignore (Lui_app.flush app);
  check "An active offscreen editor must mount before the next viewport pass"
    (!mounted=4 && Lui_store.string_prop store last "height"=Some "auto");
  let leave_viewport () =
    Platform.emit_event "lazy-unmount" (Js.Json.JObject
      ["nodeId",Js.Json.JNumber (float last);"height",Js.Json.JNumber 53.]);
    ignore (Lui_app.flush app) in
  leave_viewport ();
  check "A focused row must survive viewport exit" (Lui_store.string_prop store last "height"=Some "auto");
  Signal.set (Option.get !active_key) None;
  ignore (Lui_app.flush app);
  leave_viewport ();
  let layout = Lui_layout.create () in
  Lui_layout.sync ~width:800. ~height:600. layout store;
  check "An unfocused row must keep its measured spacer height"
    ((Option.get (Lui_layout.rect layout last)).h=53.);
  let groups = Host_interaction.lazy_mount_groups store markers in
  check "One visible journal region must publish its row latches in one event" (List.length groups=1);
  let parent,children = List.hd groups in
  check "The viewport batch must contain every row in source order" (children=markers);
  Platform.emit_event "lazy-mount" (Js.Json.JObject
    ["nodeId",Js.Json.JNumber (float parent);
     "uuids",Js.Json.JArray (Array.init 20 (fun id -> Js.Json.JString (key id)))]);
  ignore (Lui_app.flush app);
  check "Batched viewport entry must only mount rows that are currently unmounted" (!mounted=21);
  Platform.emit_event "virt-end" (Js.Json.JObject ["nodeId",Js.Json.JNumber (float parent)]);
  ignore (Lui_app.flush app);
  check "The same viewport region must handle pagination" (!paginated=1);
  let marker = Lui_store.string_prop store parent "attrs" in
  let updated_rows = 0 :: 20 :: List.init 19 (fun id -> id + 1) in
  Signal.set (Option.get !rows) updated_rows;
  ignore (Lui_app.flush app);
  check "A row insertion must keep the viewport's pagination marker stable"
    (Host_interaction.node_has_attribute store parent "data-virt-count"
     && Lui_store.string_prop store parent "attrs" = marker);
  let second = Lui_store.child_id_at store parent 1 in
  check "A row insertion must preserve all existing spacer and content nodes"
    (Lui_store.child_ids store parent = List.hd markers :: second :: List.tl markers
     && Lui_store.string_prop store second "attrs" =
       Some (Yojson.Safe.to_string (`Assoc ["data-lazy-mount", `String (key 20)]))
     && !mounted = 21);
  Signal.set (Option.get !rows) (List.tl updated_rows);
  ignore (Lui_app.flush app);
  check "Deleting a row must keep the other spacers in their existing order"
    (Lui_store.child_ids store parent = second :: List.tl markers);
  ignore (Lui_app.dispose app);
  print_endline "native viewport mount batching: OK")

let () = with_test_entry (fun () ->
  let previous = !Runtime.read_model in
  let module P = Properties_state in
  Fun.protect ~finally:(fun () ->
    Runtime.read_model := previous;
    P.ensure_primed_repo ()) (fun () ->
      Runtime.read_model := (fun () ->
        {Model.initial with repo=Some "journal-cache-fixture"; route=Model.Journals});
      let prime i = P.prime_area ("block:" ^ string_of_int i) P.empty_area_data in
      for i = 1 to 1024 do prime i done;
      check "A revisited property snapshot is warm" (P.block_area_primed "1");
      prime 1025;
      check "A long scroll releases cold snapshots and preserves recently visited ones"
        (P.block_area_primed "1" && not (P.block_area_primed "2") && P.block_area_primed "1025");
      for i = 1026 to 10000 do prime i done;
      check "The native journal property cache stays bounded"
        (Hashtbl.length P.primed <= 1024 && P.block_area_primed "10000"));
  print_endline "native journal property cache: OK")

let () = with_test_entry (fun () ->
  let store = Lui_store.create () in
  let backend = {backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let registry = Lui_extension.registry () in
  Logseq_el.register_all registry;
  Logseq_katex.register registry; Logseq_codemirror.register registry; Logseq_editor.register registry;
  let module P = Outliner_projection in
  let uuid id = "window-row-" ^ string_of_int id in
  let summary = Option.get (Decode.page_of_summary
    (Wire.Map [Wire.Keyword "block/uuid", Wire.Uuid "outline";
               Wire.Keyword "block/title", Wire.String "outline"])) in
  let page = {summary with Model.page_blocks = List.init 4200 (fun id ->
    let block = Model.empty_block ~uuid:(uuid id) ~title:(if id = 5 then "Visible preview" else "") ~is_page:false in
    if id = 0 then {block with block_db_collapsable=true} else block)} in
  let project ?previous page =
    P.create ?previous ~reuse_roots:true ~expanded:(fun ~scope:_ _ -> true)
      ~children_of:Editor_state.children_of
      [{P.section_key="outline"; repository=Some "test"; scope="main"; page; is_last=true}] in
  let projection = project page in
  let section = (List.hd projection.P.sections).section in
  let older = Model.empty_block ~uuid:"older-block" ~title:"Older journal" ~is_page:false in
  let older_page = {summary with Model.page_uuid=Some "older-journal"; page_blocks=[older]} in
  let visits = ref 0 in
  let extended = P.create ~previous:projection ~reuse_roots:true ~expanded:(fun ~scope:_ _ -> true)
    ~children_of:(fun block -> incr visits; Editor_state.children_of block)
    [{section with is_last=false}; {section with section_key="older"; page=older_page}] in
  let module S = Editor_state in
  let empty = S.String_set.empty in
  let before = {S.cv_collapsed=empty; cv_expanded=empty; cv_collapsed_ui=empty; cv_expanded_ui=empty} in
  let after = {before with S.cv_collapsed=S.String_set.singleton "older-block"} in
  let reuse = Outline_viewport_state.can_reuse_expansion in
  check "New journal collapse flags leave earlier days reusable"
    (reuse projection before after && not (reuse extended before after));
  check "Expanding an existing row must invalidate the previous projection"
    (not (reuse extended after before));
  check "Stored boundary keys match the rows after appending an older journal"
    (List.for_all (fun (s:P.projected_section) ->
      s.heading_key = P.key s.heading && s.footer_key = P.key s.footer) extended.sections);
  check "Journal pagination must only visit new blocks"
    (!visits = 1 && extended.P.row_count = projection.P.row_count + 3
     && (List.hd extended.P.sections).body == (List.hd projection.P.sections).body
     && Option.is_some (P.key_for_uuid extended ~scope:"main" ~uuid:"older-block")
     && match (List.hd extended.P.sections).footer with
        | P.Footer section -> not section.is_last | _ -> false);
  let key id = Option.value (P.key_for_uuid projection ~scope:"main" ~uuid:(uuid id))
    ~default:(uuid id) in
  let estimates = ref 0 and first_row_estimates = ref 0 in
  let source = ref None and request = ref None and page_requests = ref 0 in
  let registrations = List.length !Lazy_children.windows in
  let module Props = Properties_state in
  let property_key = "block:" ^ uuid 0 in
  let icon = Wire.Map [Wire.Keyword "property-id", Wire.Keyword "logseq.property/icon"] in
  let pills below = Props.block_properties_height {Props.empty_area_data with below} in
  check "Only visible pills reserve space and share one strip"
    (pills [icon] = 0 && pills [Wire.Nil; icon; Wire.Nil] = 32);
  (* The initial panel fills the viewport. The fixture then lays it
     out at only 40px to exercise recovery from an overestimate. *)
  let viewport = P.initial_viewport_stop (Ui_services.dom_viewport_height ()) in
  let count = 1 + int_of_float viewport / Props.panel_row_height in
  Props.prime_area property_key {Props.empty_area_data with rows=List.init count (fun _ -> Wire.Nil)};
  let app = Lui_app.create_with_extensions backend registry Model.initial (fun model _ -> model)
    (fun ctx _ _ ->
      let items = Signal.state ctx.Lui_ui.ui_scheduler projection in
      source := Some items;
      Lazy_children.window_rows ~preview_row:(Flat_outliner.journal_preview ~library:false) ~estimate_height:(fun item ->
        incr estimates;
        if P.key item = key 2 then incr first_row_estimates;
        32.) ~estimate_block_height:32.
        ~active_key:(Signal.constant ctx.ui_scheduler None)
        ~on_window_target:(fun _ reveal -> request := Some reveal)
        ~on_end:(fun () -> incr page_requests)
        ~mount:(fun ~measured:_ row ->
          Lui_elements.column ~key:(P.key (Signal.get row)) ~height:40 [])
        (Signal.value items)) in
  let previous_flush = !Runtime.app_flush in
  let previous_schedule = !Runtime.schedule_flush in
  let flush () = ignore (Lui_app.flush app) in
  Fun.protect ~finally:(fun () ->
    Props.refresh_key property_key;
    Runtime.app_flush := previous_flush;
    Runtime.schedule_flush := previous_schedule;
    ignore (Lui_app.dispose app))
    (fun () ->
      Runtime.app_flush := flush;
      Runtime.schedule_flush := (fun cb -> cb ());
      ignore (Lui_app.start app); flush ();
      let keys = (Lui_app.runtime app).Lui_runtime.runtime_reload_keys in
      let row id = List.find_opt (fun node ->
        Hashtbl.find_opt keys node = Some (key id)) (Lui_store.preorder store) in
      check "Cold rows should be represented by a bounded number of native nodes"
        (Lui_store.node_count store < 85 && row 500 = None);
      check "A primed panel limits the first mount to the visible prefix"
        (row 0 <> None && row 1 = None);
      let layout = Lui_layout.create () in
      let offset = ref 0. and reveals = ref 0 and keep = ref None in
      let width = ref 600. in
      let update ?(fast=false) () =
        Lui_layout.sync ~width:!width ~height:420. layout store;
        Lazy_children.update_windows ~fast ~height:420. ~pinned:(fun id -> !keep = Some id)
          ~rect_of:(fun id -> Option.map (fun (r : Lui_scene.rect) ->
            r.y -. !offset, r.w, r.h) (Lui_layout.rect layout id))
          ~reveal:(fun id ->
            incr reveals;
            offset := (Option.get (Lui_layout.rect layout id)).Lui_scene.y) () in
      update (); update ();
      check "Measured heights replace panel estimates and fill the viewport"
        (row 1 <> None && row 8 <> None);
      estimates := 0;
      keep := row 2;
      let pinned = Option.get !keep in
      let reveal = Option.get !request in
      check "The outline must reject a reveal for a missing key" (not (reveal (key 6000)));
      check "A cold row must accept a reveal before it has a native node" (reveal (key 500));
      check "A pending reveal must materialize its row without scrolling before layout"
        (row 500 <> None && !reveals = 0);
      update (); update ();
      check "A cold reveal must complete once and retain any physically pinned row"
        (!reveals = 1 && !offset > 10000. && row 500 <> None && row 2 = Some pinned);
      check "A cold jump in an outline with over 64 chunks must reuse distant estimates"
        (!estimates < 1000);
      first_row_estimates := 0;
      keep := None;
      update ();
      check "Scrolling without a splice must reuse measured corrections for distant rows"
        (!first_row_estimates = 0);
      check "The previous viewport should retire after scrolling away"
        (row 2 = None && row 500 <> None && Lui_store.node_count store < 105);
      let survivor = row 500 in
      let items = Option.get !source in
      let page = Option.get (Model.delete_block page (uuid 499)) in
      Signal.set items (project ~previous:projection page);
      flush (); update ();
      check "Deleting a neighboring row must retain the revealed row identity"
        (survivor <> None && row 500 = survivor);
      let root = List.hd (Lui_store.root_ids store) in
      let outline_height () =
        Lui_layout.sync ~width:!width ~height:420. layout store;
        (Option.get (Lui_layout.rect layout root)).Lui_scene.h in
      let old_height = outline_height () in
      keep := survivor;
      width := 500.;
      update (); update ();
      check "Resizing drops measurements of offscreen rows at the old width"
        (outline_height () <> old_height);
      let extent = outline_height () in
      offset := 0.;
      update ~fast:true (); update ~fast:true ();
      check "A fling preserves the extent and pinned row without mounting crossed editors"
        (outline_height () = extent && row 2 = None && row 500 = survivor);
      keep := None;
      update ();
      check "The first settling pass restores the leading rows in a bounded batch"
        (row 0 <> None && row 2 = None);
      check "Visible unmeasured rows keep their preview during settling"
        (row 5 = None && List.exists (fun id ->
           Lui_store.string_prop store id "text" = Some "Visible preview") (Lui_store.preorder store));
      for _ = 1 to 12 do update () done;
      let restored = row 9 in
      check "Settling without further input restores the viewport and retires distant rows"
        (restored <> None && row 500 = None);
      update ~fast:true ();
      check "A second fling retains already rendered visible rows" (row 9 = restored);
      let reversal_row = row 2 in
      check "The reversal fixture must start with its row rendered" (reversal_row <> None);
      offset := 300.;
      update ~fast:true ();
      check "A medium-fast scroll keeps recently rendered rows through the reversal band"
        (row 2 = reversal_row);
      offset := 160.;
      update ~fast:true ();
      check "Reversing within that band never turns the rendered row into a preview"
        (row 2 = reversal_row);
      offset := 600.;
      update ~fast:true ();
      check "The reversal stability band stays bounded" (row 2 = None);
      offset := 0.;
      update ~fast:true ();
      update ();
      check "A distant outline end does not request a page" (!page_requests = 0);
      let report_extent ~top extent =
        Lazy_children.update_windows ~height:420. ~pinned:(fun _ -> false)
          ~rect_of:(fun node -> if node = root then Some (top, !width, extent) else None)
          ~reveal:ignore () in
      let report_bottom = report_extent ~top:0. in
      report_bottom 800.;
      report_bottom 800.;
      check "A stable near-end position requests one page" (!page_requests = 1);
      report_bottom 900.;
      check "A later near-end position can request another page" (!page_requests = 2);
      report_bottom 600.;
      report_bottom 600.;
      check "A shorter measured outline requests another page once" (!page_requests = 3);
      report_extent ~top:0. 1400.;
      check "An appended page outside the preload band does not request another" (!page_requests = 3);
      report_extent ~top:(-800.) 1400.;
      report_extent ~top:(-800.) 1400.;
      check "Scrolling an appended page back to the same bottom requests another page once"
        (!page_requests = 4);
      let jump_to_gap () =
        let target = ref None in
        Lazy_children.update_windows ~height:420. ~at_end:true ~pinned:(fun _ -> false)
          ~anchor:(fun anchor -> target := Some anchor)
          ~rect_of:(fun node -> if node = root then Some (-100000., !width, 100420.) else None)
          ~reveal:ignore ();
        !target in
      check "A jump into an unmounted tail anchors the outline even without a visible row"
        (jump_to_gap () = Some (`End root));
      check "A settled viewport cannot leave an end correction for a later edit"
        (jump_to_gap () = None);
      (* A pending day is represented by a heading and a body placeholder.
         Loading the body inserts rows before the actual footer. *)
      let cold = {section with page={summary with Model.page_outline_pending=true}; is_last=false} in
      let next = {section with section_key="next"; page=older_page} in
      let publish first =
        let journals = P.create ~expanded:(fun ~scope:_ _ -> true)
            ~children_of:Editor_state.children_of [first; next] in
        Signal.set items journals;
        flush (); update (); update () in
      let boundary item = List.find_opt (fun node ->
        Hashtbl.find_opt keys node = Some (P.key item)) (Lui_store.preorder store) in
      offset := 0.;
      publish cold;
      let placeholder = boundary (P.Footer cold) in
      check "Do not publish a later date before a visible pending body has a height"
        (placeholder <> None && boundary (P.Header next) = None);
      let anchor = ref None in
      Lazy_children.update_windows ~height:420. ~top:48. ~pinned:(fun _ -> false)
        ~anchor:(fun id -> anchor := Some id)
        ~rect_of:(fun id -> Option.map (fun (r : Lui_scene.rect) ->
          r.y, r.w, r.h) (Lui_layout.rect layout id)) ~reveal:ignore ();
      check "The pending body must not anchor the eventual footer" (!anchor = None);
      let loaded = {cold with page={summary with Model.page_blocks=[List.hd page.page_blocks]}} in
      publish loaded;
      check "After loading, show the body and next day with a new footer"
        (row 0 <> None && boundary (P.Header next) <> None
         && boundary (P.Footer loaded) <> None && boundary (P.Footer loaded) <> placeholder);
      let today_page =
        {summary with Model.page_journal_day=Some (Dates.today_journal_day ());
          page_outline_pending=false; page_blocks=[]} in
      let today = {section with page=today_page; is_last=false} in
      offset := 0.;
      publish today;
      let today_footer = boundary (P.Footer today) in
      check "The visible today footer fixture must mount" (today_footer <> None);
      offset := 500.;
      update ();
      check "Today's displayed journal footer stays mounted after leaving the window"
        (boundary (P.Footer today) = today_footer));
  check "Disposing the outline must release its viewport registration"
    (List.length !Lazy_children.windows = registrations);
  print_endline "native sparse outline, cold reveal and pinned row lifetime: OK")

let () = with_test_entry (fun () ->
  let store = Lui_store.create () in
  let backend = {backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let registry = Lui_extension.registry () in
  Logseq_el.register_all registry;Logseq_katex.register registry;
  Logseq_codemirror.register registry;
  let app = Lui_app.create_with_extensions backend registry Model.initial
      (fun model _ -> model) (fun _ _ _ ->
        Logseq_el.el ~attrs:["id","cache-lifetime"; "data-payload",String.make 100000 'x'] []) in
  ignore (Lui_app.start app); ignore (Lui_app.flush app);
  let rt = Lui_app.runtime app in
  let id = List.find (fun id -> Lui_store.string_prop store id "attrs" <> None)
      (Lui_store.preorder store) in
  let snapshot = Native_embed.ext_snapshot rt id in
  let weak = Weak.create 1 in
  Weak.set weak 0 (Some snapshot);
  ignore (Ui_dom_native.el_of snapshot);
  Dom_ext.overlay_set_attr id "data-highlighted" "";
  Dom_ext.set_value snapshot "temporary text";
  ignore (Dom_ext.note_node_rect (Js.Json.JObject ["nodeId",Js.Json.JNumber (float id);
    "rect",Js.Json.JObject ["width",Js.Json.JNumber 100.]; "ref",snapshot]));
  Dom_ext.note_node_natural_size (Js.Json.JObject ["nodeId",Js.Json.JNumber (float id)]);
  check "Live attributes were not cached" (Hashtbl.mem Native_embed.attrs_parse_cache id);
  Lui_runtime.set_extension_prop rt id "style-class" (StringValue "updated-class");
  ignore (Lui_app.flush app);
  Native_embed.invalidate_stale_snapshots rt;
  check "A live extension lost its parsed attributes after another property changed"
    (Hashtbl.mem Native_embed.attrs_parse_cache id);
  check "A live extension lost its DOM mutation overlay"
    (Hashtbl.mem Dom_ext.overlays id);
  Lui_runtime.remove_extension_prop rt id "attrs";
  ignore (Lui_app.flush app);
  Native_embed.invalidate_stale_snapshots rt;
  check "Removed attributes remain in the parsed snapshot cache"
    (not (Hashtbl.mem Native_embed.attrs_parse_cache id));
  ignore (Lui_app.dispose app);
  Native_embed.invalidate_stale_snapshots rt;
  check "Disposed row attributes remain retained" (not (Hashtbl.mem Native_embed.attrs_parse_cache id));
  check "Disposed DOM overlays remain retained" (not (Hashtbl.mem Dom_ext.overlays id));
  check "Disposed geometry remains retained" (not (Hashtbl.mem Dom_ext.rect_store id));
  check "Disposed image measurements remain retained" (not (Hashtbl.mem Dom_ext.natural_store id));
  check "Disposed editor fields remain retained" (not (Hashtbl.mem Dom_ext.live_fields "cache-lifetime"));
  check "Disposed reference geometry remains retained" (not (Hashtbl.mem Dom_ext.ref_rect_store "cache-lifetime"));
  Gc.full_major (); Gc.full_major ();
  check "Disposed element handles retain their snapshots" (not (Weak.check weak 0));
  print_endline "native snapshot cache lifetime: OK")

let () = with_test_entry (fun () ->
  let store=Lui_store.create () in
  let backend={backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let app=Lui_app.create backend Model.initial (fun model _ -> model)
    (fun _ _ _ ->
      let rec nest depth child = if depth=0 then child
        else Lui_elements.column ~style_class:"ancestor" [nest (depth-1) child] in
      Lui_elements.column
        [Lui_elements.text ~value:"earlier sibling" [];
         nest 70 (Lui_elements.column (List.init 1000 (fun _ ->
           Lui_elements.text ~value:"deep snapshot leaf" [])))]) in
  let old_app= !Native_embed.current_app in
  Fun.protect ~finally:(fun () ->
    ignore (Lui_app.dispose app);
    Native_embed.invalidate_stale_snapshots (Lui_app.runtime app);
    Native_embed.current_app := old_app) (fun () ->
    Native_embed.current_app := Some app;
    ignore (Lui_app.start app); ignore (Lui_app.flush app);
    let rt=Lui_app.runtime app in
    Native_embed.invalidate_stale_snapshots rt;
    let ids=Lui_store.preorder store in
    List.iter (fun id -> ignore (Native_embed.shallow_of rt id)) ids;
    let before=Gc.allocated_bytes () in
    let snapshots=Native_embed.collect_subtree (Lui_app.root_node app) in
    let allocated=Gc.allocated_bytes () -. before in
    Printf.printf "native deep subtree snapshots allocated %.0f bytes\n%!" allocated;
    check "Subtree snapshots allocate a redundant traversal list" (allocated <= 224000.);
    check "Subtree collection changed preorder"
      (List.map (fun el -> int_of_float (Option.get (Dom_ext.num_prop "node-id" el))) snapshots=ids);
    List.iter2 (fun id snapshot ->
      check "Collected snapshot differs from its event target"
        (snapshot=Native_embed.ext_snapshot rt id)) ids snapshots;
    let leaves=List.filter (fun el -> Dom_ext.str_prop "text" el=Some "deep snapshot leaf") snapshots in
    check "Deep snapshot lost a leaf or changed its ancestor limit"
      (List.length leaves=1000 && List.for_all (fun el -> List.length (Dom_ext.ancestors_of el)=64) leaves);
    let leaf=List.hd leaves in
    let leaf_id=int_of_float (Option.get (Dom_ext.num_prop "node-id" leaf)) in
    check "A scoped subtree lost ancestors outside its collection root"
      (Native_embed.collect_subtree leaf_id=[leaf]);
    check "A cached subtree changed its snapshots"
      (Native_embed.collect_subtree (Lui_app.root_node app)==snapshots));
  print_endline "native shared snapshot ancestry: OK")

let () = with_test_entry (fun () ->
  let store=Lui_store.create () in
  let backend={backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let app=Lui_app.create backend Model.initial (fun model _ -> model)
    (fun _ _ _ -> Lui_elements.column (List.init 1000 (fun id ->
      Lui_elements.text ~value:("snapshot row " ^ string_of_int id)
        ~data_attrs:["data-owner",string_of_int id; "data-detail",String.make 64 'x'] []))) in
  let old_app= !Native_embed.current_app in
  Fun.protect ~finally:(fun () ->
    ignore (Lui_app.dispose app);
    Native_embed.invalidate_stale_snapshots (Lui_app.runtime app);
    Native_embed.current_app := old_app) (fun () ->
    Native_embed.current_app := Some app;
    ignore (Lui_app.start app); ignore (Lui_app.flush app);
    let rt=Lui_app.runtime app in
    let root=Lui_app.root_node app in
    ignore (Native_embed.collect_subtree root);
    let target=List.find (fun id -> Lui_store.string_prop store id "text"=Some "snapshot row 0")
      (Lui_store.preorder store) in
    let sibling=List.find (fun id -> Lui_store.string_prop store id "text"=Some "snapshot row 1")
      (Lui_store.preorder store) in
    let original=Native_embed.shallow_of rt sibling in
    Lui_runtime.set_prop rt target TextValue (StringValue "changed snapshot row");
    ignore (Lui_app.flush app);
    let before=Gc.allocated_bytes () in
    let snapshots=Native_embed.collect_subtree root in
    let bytes=Gc.allocated_bytes () -. before in
    Printf.printf "native one-row snapshot refresh allocated %.0f bytes\n%!" bytes;
    check "Snapshot refresh allocates a redundant traversal list" (bytes <= 230000.);
    check "An unrelated row lost its cached immutable snapshot"
      (original==Native_embed.shallow_of rt sibling);
    check "A changed row returned its old snapshot text"
      (List.exists (fun el -> Dom_ext.str_prop "text" el=Some "changed snapshot row") snapshots);
    Lui_runtime.set_prop rt target DataAttrs
      (StringValue (Lui_protocol.data_attrs_encode ["data-owner","updated"]));
    ignore (Lui_app.flush app);
    let updated=Native_embed.ext_snapshot rt target in
    check "A changed attribute returned stale parsed data"
      (Dom_ext.el_attr updated "data-owner"=Some "updated"));
  print_endline "native per-node snapshot reuse: OK")

let () = with_test_entry (fun () ->
  let store=Lui_store.create () in
  let backend={backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let registry=Lui_extension.registry () in
  List.iter (fun name -> Lui_extension.register_component registry
    (Lui_extension.component name [profile MacOS GenericHost] false [] [] []))
    ["snapshot-first";"snapshot-second"];
  let app=Lui_app.create_with_extensions backend registry Model.initial
    (fun model _ -> model) (fun _ _ _ -> Lui_elements.column []) in
  ignore (Lui_app.start app); ignore (Lui_app.flush app);
  let rt=Lui_app.runtime app in
  let old_app= !Native_embed.current_app in
  Fun.protect ~finally:(fun () ->
    ignore (Lui_app.dispose app);Native_embed.invalidate_stale_snapshots rt;
    Native_embed.current_app := old_app) (fun () ->
    Native_embed.current_app := Some app;
    let saved=Lui_runtime.checkpoint rt in
    let old_id=Lui_runtime.create_node rt Text in
    Lui_runtime.insert_child rt (Lui_app.root_node app) old_id 0;
    ignore (Native_embed.ext_snapshot rt old_id);
    ignore (Native_embed.collect_subtree (Lui_app.root_node app));
    Lui_runtime.restore rt saved;
    let new_id=Lui_runtime.create_node rt Button in
    Lui_runtime.insert_child rt (Lui_app.root_node app) new_id 0;
    check "Rollback did not reuse the candidate identity" (new_id=old_id);
    check "Reused node identity returned the previous kind"
      (Dom_ext.tag_name (Native_embed.ext_snapshot rt new_id)="button");
    check "A rollback with equal pending-operation counts reused a stale subtree"
      (List.exists (fun el -> Dom_ext.num_prop "node-id" el=Some (float new_id)
        && Dom_ext.tag_name el="button")
        (Native_embed.collect_subtree (Lui_app.root_node app)));
    Lui_runtime.restore rt saved;
    let old_extension=Lui_runtime.create_extension_node rt "snapshot-first" in
    ignore (Native_embed.ext_snapshot rt old_extension);
    Lui_runtime.restore rt saved;
    let new_extension=Lui_runtime.create_extension_node rt "snapshot-second" in
    check "Reused extension identity returned the previous identifier"
      (new_extension=old_extension
       && Dom_ext.tag_name (Native_embed.ext_snapshot rt new_extension)="snapshot-second");
    Lui_runtime.restore rt saved);
  print_endline "native snapshot identity after rollback: OK")

let () = with_test_entry (fun () ->
  let make text =
    let store=Lui_store.create () in
    let backend={backend_profile=profile MacOS GenericHost;
      apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
    let app=Lui_app.create backend Model.initial (fun model _ -> model)
      (fun _ _ _ -> Lui_elements.column [Lui_elements.text ~value:text []]) in
    ignore (Lui_app.start app);ignore (Lui_app.flush app);app in
  let first=make "first runtime" and second=make "second runtime" in
  let old_app= !Native_embed.current_app in
  Fun.protect ~finally:(fun () ->
    List.iter (fun app -> ignore (Lui_app.dispose app);
      Native_embed.invalidate_stale_snapshots (Lui_app.runtime app)) [first;second];
    Native_embed.current_app := old_app) (fun () ->
    List.iter (fun (app,text) ->
      Native_embed.current_app := Some app;
      let snapshots=Native_embed.collect_subtree (Lui_app.root_node app) in
      check "Snapshot cache crossed application ownership"
        (List.exists (fun el -> Dom_ext.str_prop "text" el=Some text) snapshots))
      [first,"first runtime";second,"second runtime";first,"first runtime"]);
  check "Snapshot ownership retains a disposed runtime"
    (Option.is_none !Native_embed.snapshot_owner);
  print_endline "native snapshot runtime ownership: OK")

let () =
  let snapshot id = Js.Json.JObject ["node-id",Js.Json.JNumber (float id)] in
  let original = Ui_dom_native.el_of (snapshot 700001) in
  check "An element must contain itself before other lookups" (original.contains original);
  for id=700002 to 702002 do ignore (Ui_dom_native.el_of (snapshot id)) done;
  check "A held element handle must keep its identity after repeated pointer lookups"
    (original.contains original);
  let same = Ui_dom_native.el_of (snapshot 700001) in
  Gc.full_major ();
  check "Separate snapshots of the same element must share containment identity"
    (original.contains same && same.contains original);
  let child = Ui_dom_native.el_of (Js.Json.JObject ["node-id",Js.Json.JNumber 702003.;
    "ancestors",Js.Json.JArray [|snapshot 700001|]]) in
  check "Containment must preserve its direction between parent and child"
    (original.contains child && not (child.contains original));
  print_endline "native held element identity: OK"

let () = with_test_entry (fun () ->
  let target = Js.Json.JObject ["text",Js.Json.JString (String.make 100000 'x')] in
  let payload = Js.Json.JObject ["nodeId",Js.Json.JNumber 910001.; "target",target] in
  let old_parent = !Platform.dom_parent_of in
  let old_capture = Hashtbl.find_opt Platform.capture_listeners "mousemove"
  and old_window = Hashtbl.find_opt Platform.window_listeners "mousemove" in
  let restore table value = match value with
    | Some listeners -> Hashtbl.replace table "mousemove" listeners
    | None -> Hashtbl.remove table "mousemove" in
  Fun.protect ~finally:(fun () ->
    Platform.dom_parent_of := old_parent;
    Platform.unregister_dom_handlers 910001; Platform.unregister_dom_handlers 910002;
    restore Platform.capture_listeners old_capture;
    restore Platform.window_listeners old_window) (fun () ->
    Platform.dom_parent_of := (function 910001 -> Some 910002 | _ -> None);
    let order = ref [] in
    Hashtbl.replace Platform.capture_listeners "mousemove"
      [fun event -> check "Document capture lost its original target"
        (Ui_dom_native.jfield "target" event = Some target)];
    Hashtbl.replace Platform.window_listeners "mousemove" [];
    Platform.register_dom_handler 910001 ~events:"click pointerdown"
      (fun _ _ -> failwith "Unsubscribed pointer handler ran");
    let before = Gc.allocated_bytes () in
    for _=1 to 100 do Platform.emit_event "mousemove" payload done;
    let bytes = (Gc.allocated_bytes () -. before) /. 100. in
    Printf.printf "native document-only motion allocated %.0f bytes/event\n%!" bytes;
    check "Document-only mouse movement serialized an unused node snapshot" (bytes <= 16384.);
    Hashtbl.replace Platform.capture_listeners "mousemove" [fun _ -> order := ["capture"]];
    Hashtbl.replace Platform.window_listeners "mousemove" [fun _ -> order := !order @ ["window"]];
    Platform.register_dom_handler 910001 ~events:"mousemove" (fun _ json ->
      let event = Js.Json.parseExn (Option.get json) in
      check "Element mousemove lost its complete snapshot"
        (Ui_dom_native.jfield "target" event = Some target);
      order := !order @ ["child"]);
    Platform.register_dom_handler 910002 ~events:"mousemove"
      (fun _ _ -> order := !order @ ["parent"]);
    Platform.emit_event "mousemove" payload;
    check "Pointer capture and bubbling order changed"
      (!order = ["capture";"child";"parent";"window"]);
    Hashtbl.replace Platform.capture_listeners "mousemove"
      [fun _ -> order := ["capture"]; Platform.request_stop ()];
    Platform.emit_event "mousemove" payload;
    check "Stopped capture still reached element handlers" (!order = ["capture"]));
  print_endline "native pointer event serialization: OK")

let () =
  let name = "listener-order-regression" in
  let order = ref [] in
  Fun.protect ~finally:(fun () ->
      Hashtbl.remove Platform.capture_listeners name;
      Hashtbl.remove Platform.window_listeners name) (fun () ->
      Platform.add_event_listener ~capture:true name (fun _ ->
          order := !order @ ["recorder"]; Platform.request_stop ());
      Platform.add_event_listener ~capture:true name (fun _ ->
          order := !order @ ["global-shortcut"]);
      Platform.add_event_listener name (fun _ ->
          order := !order @ ["window"]);
      Platform.emit_event name (Js.Json.JObject []);
      check "Earlier keyboard capture must suppress later global shortcuts"
        (!order = ["recorder"]));
  let name = "listener-order-unhandled" in
  order := [];
  Fun.protect ~finally:(fun () ->
      Hashtbl.remove Platform.capture_listeners name;
      Hashtbl.remove Platform.window_listeners name) (fun () ->
      List.iter (fun (capture, label) ->
          Platform.add_event_listener ~capture name (fun _ ->
              order := !order @ [label]))
        [true,"capture-first"; true,"capture-second";
         false,"window-first"; false,"window-second"];
      Platform.emit_event name (Js.Json.JObject []);
      check "Native listeners must retain registration order in each phase"
        (!order = ["capture-first";"capture-second";"window-first";"window-second"]));
  print_endline "native listener registration order: OK"

let () =
  let received = ref 0 and store = Lui_store.create () in
  let current_model = ref (Edit_model.create "") in
  let apply_input input =
    incr received;
    current_model := Edit_input.handle ~route:Edit_input.no_route
      ~conduit:Edit_input.no_conduit !current_model input
  in
  let branches = ref None in
  let old_app = !Native_embed.current_app
  and old_target = !Platform.event_target_of in
  let old_capture = Hashtbl.find_opt Platform.capture_listeners "keydown"
  and old_pointer = Hashtbl.find_opt Platform.capture_listeners "mousemove"
  and old_mousedown = Hashtbl.find_opt Platform.capture_listeners "mousedown" in
  let app = Native_embed.with_entry_lock (fun () ->
    let registry = Lui_extension.registry () in
    Logseq_editor.register registry;
    let backend = {backend_profile=profile MacOS GenericHost;
      apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
    let app = Lui_app.create_with_extensions backend registry Model.initial
      (fun (model : Model.t) (_ : Action.t) -> model) (fun context _ _ ->
        let items = Signal.state context.Lui_ui.ui_scheduler [0] in
        branches := Some items;
        let source = Signal.value items in
        Lui_elements.keyed ~source ~key:Fun.id ~cmp:Int.compare ~mount:(fun item ->
          let block_id = "key-owner-" ^ string_of_int (Signal.get item) in
          let model = Signal.constant context.Lui_ui.ui_scheduler
            (Edit_model.create "key regression") in
          Edit_view.view ~model
            ~frame:(Signal.constant context.Lui_ui.ui_scheduler Edit_input.empty_frame)
            ~block_id ~cls:"" ~on_input:apply_input)) in
    Native_embed.current_app := Some app;
    Platform.event_target_of := (fun id -> Some (Native_embed.ext_snapshot (Lui_app.runtime app) id));
    Hashtbl.replace Platform.capture_listeners "keydown" [];
    ignore (Lui_app.start app); ignore (Lui_app.flush app);
    app) in
  let editor_id () = List.find (fun id -> Lui_store.kind store id = "extension:logseq-editor")
    (Lui_store.preorder store) in
  let key id = Native_embed.keyboard_event id
      (Printf.sprintf "{\"nodeId\":%d,\"key\":\"Enter\"}" id)
      "{\"key\":\"Enter\"}" in
  Fun.protect ~finally:(fun () ->
    Native_embed.with_entry_lock (fun () -> ignore (Lui_app.dispose app));
    Native_embed.current_app := old_app;
    Platform.event_target_of := old_target;
    List.iter (fun (name, previous) -> match previous with
      | Some listeners -> Hashtbl.replace Platform.capture_listeners name listeners
      | None -> Hashtbl.remove Platform.capture_listeners name)
      ["keydown",old_capture; "mousemove",old_pointer; "mousedown",old_mousedown]) (fun () ->
      let original = editor_id () in
      ignore (Native_embed.pump ());
      let order = ref [] in
      Hashtbl.replace Platform.capture_listeners "mousedown" [fun _ ->
        order := !order @ ["mousedown"]];
      Hashtbl.replace Platform.capture_listeners "keydown" [fun _ ->
        order := !order @ ["keydown"]];
      Native_embed.platform_event (Printf.sprintf
        "mousedown\n{\"nodeId\":%d}" original);
      ignore (key original);
      check "Queued pointer input must precede a synchronous key"
        (!order = ["mousedown"; "keydown"]);
      received := 0;
      current_model := Edit_model.create "";
      Hashtbl.replace Platform.capture_listeners "keydown" [fun _ ->
        Host.enqueue (fun () -> Signal.set (Option.get !branches) [1]; ignore (Lui_app.flush app))];
      ignore (key original);
      check "An async remount between document and editor dispatch dropped Enter" (!received=1);
      ignore (Native_embed.pump ());
      Hashtbl.replace Platform.capture_listeners "keydown" [];
      let next = editor_id () in
      check "Queued refresh did not remount the editor" (next <> original);
      ignore (key next);
      check "The remounted editor lost its next Enter" (!received=2);
      Hashtbl.replace Platform.capture_listeners "keydown" [fun _ ->
        incr received; Signal.set (Option.get !branches) [2]; ignore (Lui_app.flush app)];
      ignore (key next);
      check "A document-owned key was also delivered to a disposed editor" (!received=3);
      let next = editor_id () in
      List.iter (fun consumed -> List.iter (fun (name, expected_source, expected_caret) ->
        current_model := Edit_model.select (Edit_model.create "abcdef") ~anchor:3 ~focus:3;
        let before = !received in
        Hashtbl.replace Platform.capture_listeners "keydown"
          (if consumed then [fun _ ->
            apply_input (Edit_input.Key (Edit_model.key_ev name, false));
            Platform.request_prevent ()] else []);
        let prevented, _ = Native_embed.keyboard_event next
          (Printf.sprintf "{\"nodeId\":%d,\"key\":\"%s\"}" next name)
          (Printf.sprintf "{\"key\":\"%s\"}" name) in
        check "The keyboard transaction must return document cancellation"
          (prevented = consumed);
        check (name ^ " must be delivered exactly once") (!received=before+1);
        check (name ^ " must edit exactly one character")
          ((!current_model).Edit_model.source=expected_source
           && (!current_model).Edit_model.caret=expected_caret))
        ["ArrowLeft","abcdef",2; "ArrowRight","abcdef",4; "Backspace","abdef",2])
        [false;true];
      let pointer = ref None in
      Hashtbl.replace Platform.capture_listeners "mousemove" [fun payload -> pointer:=Some payload];
      List.iter (fun (x,y,dx,dy) ->
        pointer := None;
        let number = Native_embed.json_number in
        Native_embed.platform_event (Printf.sprintf
          "mousemove\n{\"nodeId\":%d,\"clientX\":%s,\"clientY\":%s,\"movementX\":%s,\"movementY\":%s}"
          next (number x) (number y) (number dx) (number dy));
        ignore (Native_embed.pump ());
        let payload = Option.get !pointer in
        let event = Ui_dom_native.ev_of payload in
        check "Pointer JSON must preserve its target and coordinates"
          (Option.is_some event.Ui_services.target && event.x=x && event.y=y);
        let field name = match payload with
          | Js.Json.JObject fields -> Js.Json.decodeNumber (List.assoc name fields)
          | _ -> None in
        check "Pointer JSON must preserve integer and fractional movement"
          (field "movementX"=Some dx && field "movementY"=Some dy))
        [216.,342.,0.,-8.; 216.123456789,342.5,0.25,-1.5; 0.,0.,1e-8,0.]);
  print_endline "native atomic editor key delivery and pointer JSON: OK"

let () =
  let store = Lui_store.create () in
  let scene = Lui_scene.create
    ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:512 ~h:512)
    ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:512 ~h:512) in
  let engine = Text_engine.create ~scene:(fun () -> scene)
    ~scale:(fun () -> 2.) ~store:(fun () -> store) in
  let caches = Array.init 21 (fun _ -> Host_interaction.overlay_cache ()) in
  let foreground = Lui_scene.color 0 0 0 255 in
  let frame sample =
    scene.glyphs <- [];
    Array.iteri (fun index cache ->
      let value = if index=0 then Printf.sprintf "Heap: %d MB" sample
        else "Unchanged performance measurement" in
      let rect = Lui_scene.rect 2000. (float index *. 32.) 800. 32. in
      ignore (Host_interaction.overlay_cached cache ~key:value scene (fun () ->
        Text_engine.text_ops engine 0 rect foreground value))) caches;
    Host_interaction.seal_overlay scene in
  frame 99;
  let original = List.nth scene.glyphs 20 in
  frame 100;
  let current = List.find_opt (fun glyph -> glyph.Lui_scene.gbox.gx=original.gbox.gx
    && glyph.gbox.gy=original.gbox.gy && glyph.gu=original.gu && glyph.gv=original.gv) scene.glyphs in
  check "Changing the number of metrics digits reshaped unrelated labels"
    (match current with Some glyph -> glyph == original | None -> false);
  let before = Gc.allocated_bytes () in
  for sample=101 to 120 do frame sample done;
  let allocated = (Gc.allocated_bytes () -. before) /. 20. in
  Printf.printf "native metrics label refresh allocated %.0f bytes/frame\n%!" allocated;
  check "A metrics update regenerated every unchanged text label" (allocated <= 131072.);
  print_endline "native metrics label retention: OK"

let () =
  let errors=ref [] in
  let verify message condition = if not condition then errors := message :: !errors in
  List.iter (fun kind ->
    let store=Lui_store.create () in
    Lui_store.apply_batch store {generation=1;ops=[CreateNode (1,kind);
      SetProp (1,TextValue,StringValue "x");
      CreateNode (2,Text);SetProp (2,TextValue,StringValue "Unchanged caption")
    ]};
    if kind=Text then
      Lui_store.apply_op store (SetProp (1,StyleClass,StringValue "ed-r ed-raw"));
    let scene=Lui_scene.create
      ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:64 ~h:64)
      ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:64 ~h:64) in
    let engine=Text_engine.create ~scene:(fun () -> scene) ~scale:(fun () -> 2.)
      ~store:(fun () -> store) in
    let rect=Lui_scene.rect 0. 0. 420. 400. in
    let caption,_,_=Text_engine.text_layout engine 2 rect "Unchanged caption" in
    ignore (Text_engine.text_layout engine 1 rect "x");
    Gc.full_major ();
    let before=(Gc.stat ()).live_words in
    let previous=Weak.create 1 in
    for length=1 to 200 do
      let text=String.make length 'x' in
      Lui_store.apply_op store (SetProp (1,TextValue,StringValue text));
      ignore (Text_engine.measure_text ~width:420. engine 1 text);
      let layout,_,_=Text_engine.text_layout engine 1 rect text in
      if length=199 then Weak.set previous 0 (Some layout);
      ignore (Text_engine.measure_text engine 1 (String.sub text 0 (length/2)))
    done;
    Gc.full_major ();
    let retained=((Gc.stat ()).live_words-before)*8 in
    Printf.printf "native edited text kind=%s retained %d bytes after 200 updates\n%!"
      (if kind=Text then "rich" else "input") retained;
    verify "Editing retained a superseded paragraph layout" (Weak.get previous 0=None);
    verify "Editing retained more than 2 MiB of layout history" (retained <= 2*1024*1024);
    let disposed=Weak.create 1 in
    (let text=String.make 200 'x' in
     let current,_,_=Text_engine.text_layout engine 1 rect text in
     Weak.set disposed 0 (Some current);
     ignore (Text_engine.measure_text engine 1 (String.sub text 0 100));
     let repeated,_,_=Text_engine.text_layout engine 1 rect text in
     verify "Caret-prefix measurement evicted the current wrapped layout" (current==repeated));
    let repeated_caption,_,_=Text_engine.text_layout engine 2 rect "Unchanged caption" in
    verify "Editing invalidated an unrelated caption layout" (caption==repeated_caption);
    Lui_store.apply_op store (DropNode 1);
    ignore (Text_engine.text_layout engine 2 rect "Unchanged caption");
    Gc.full_major ();
    let live_caption,_,_=Text_engine.text_layout engine 2 rect "Unchanged caption" in
    verify "Editor disposal invalidated the live caption cache" (caption==live_caption);
    verify "A disposed editor retained its current layout" (Weak.get disposed 0=None)
  ) [Text;Input];
  List.iter prerr_endline (List.rev !errors);
  check "Native edited layout ownership failed" (!errors=[]);
  print_endline "native edited layout ownership: OK"

let () =
  let ancestors = Array.init 64 (fun id -> Js.Json.JObject
    ["node-id",Js.Json.JNumber (float id); "class",Js.Json.JString "container wrapper"] ) in
  let snapshot = Js.Json.JObject ["node-id",Js.Json.JNumber 100.;
    "class",Js.Json.JString "text"; "ancestors",Js.Json.JArray ancestors] in
  let before = Gc.allocated_bytes () in
  for _=1 to 100 do
    check "Missing hover selector unexpectedly matched"
      (Dom_ext.closest snapshot ".missing, [data-tooltip]" = None)
  done;
  let allocated = (Gc.allocated_bytes () -. before) /. 100. in
  Printf.printf "native closest on 64 ancestors allocated %.0f bytes/query\n%!" allocated;
  check "Hover closest reparses selectors and copies ancestor paths per candidate"
    (allocated <= 16384.);
  print_endline "native closest allocation: OK"

let () = with_test_entry (fun () ->
  let store = Lui_store.create () in
  let backend = {backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let app = Lui_app.create backend Model.initial (fun model _ -> model)
    (fun _ _ _ -> Lui_elements.column ~style_class:"outer block"
      [Lui_elements.column ~style_class:"inner block"
        [Lui_elements.text ~value:"selector target" []]]) in
  ignore (Lui_app.start app); ignore (Lui_app.flush app);
  let target = List.find (fun id -> Lui_store.string_prop store id "text" = Some "selector target")
    (Lui_store.preorder store) in
  let snapshot = Native_embed.ext_snapshot (Lui_app.runtime app) target in
  let nearest = Option.get (Dom_ext.closest snapshot ".block") in
  check "Native closest selects an outer block instead of the nearest block"
    (Dom_ext.str_prop "class" nearest = Some "inner block");
  check "A descendant was incorrectly used as the ancestor of an outer candidate"
    (Dom_ext.closest snapshot ".inner .outer" = None);
  check "Closest lost a valid ancestor selector"
    (Dom_ext.closest snapshot ".outer .inner" <> None);
  ignore (Lui_app.dispose app);
  print_endline "native nearest ancestor selectors: OK")

let () =
  let element id class_ ancestors = Js.Json.JObject
    ["node-id",Js.Json.JNumber (float id); "class",Js.Json.JString class_;
     "ancestors",Js.Json.JArray (Array.of_list ancestors)] in
  let scope = element 200000 "scope" [] in
  let direct = element 200001 "item" [scope] in
  let wrapper = element 200002 "wrapper" [scope] in
  let nested = element 200003 "item" [wrapper;scope] in
  let rows = List.init 1000 (fun id -> element (id+300000) "row item" [scope]) in
  let before = Gc.allocated_bytes () in
  for _=1 to 20 do
    check "Compiled native selector changed query results"
      (List.length (Dom_ext.query_selector_all_scoped ~scope ~els:rows ".item")=1000)
  done;
  let allocated = (Gc.allocated_bytes () -. before) /. 20. in
  Printf.printf "native 1000-row query allocated %.0f bytes/query\n%!" allocated;
  check "Native queries recompile the same selector for each candidate" (allocated <= 262144.);
  let results = Dom_ext.query_selector_all_scoped ~scope ~els:[direct;wrapper;nested] ":scope > .item" in
  check "A direct-child selector also matched nested descendants" (results=[direct]);
  check "A descendant selector lost nested matches"
    (Dom_ext.query_selector_all_scoped ~scope ~els:[direct;wrapper;nested] ":scope .item"
      = [direct;nested]);
  print_endline "native scoped selector compilation: OK"

let () =
  let ancestors = Array.init 64 (fun id -> Js.Json.JObject
    ["node-id",Js.Json.JNumber (float id); "class",Js.Json.JString "container scope"]) in
  let rows = List.init 1000 (fun id -> Js.Json.JObject
    ["node-id",Js.Json.JNumber (float (id+1000)); "class",Js.Json.JString "row item";
     "ancestors",Js.Json.JArray ancestors]) in
  let scope = ancestors.(63) in
  List.iter (fun (selector,expected) ->
    let before = Gc.allocated_bytes () in
    for _=1 to 20 do
      check "Native deep query changed matching results"
        (List.length (Dom_ext.query_selector_all_scoped ~scope ~els:rows selector)=expected)
    done;
    let allocated = (Gc.allocated_bytes () -. before) /. 20. in
    Printf.printf "native 1000-row deep query %s allocated %.0f bytes/query\n%!"
      selector allocated;
    check "Native queries copied ancestor paths that matching did not need"
      (allocated <= 262144.)
  ) [".item",1000; ".ui__dropdown-menu-content",0; ".scope .missing",0;
      ".missing, .ui__dropdown-menu-content",0];
  print_endline "native unused query ancestry allocation: OK"

let () = with_test_entry (fun () ->
  let previous_app = !Native_embed.current_app in
  let previous_editor = !Editor_state.st in
  let previous_elements = !Dom_ext.doc_elements_provider in
  let previous_pending = !Editor_state.structure_owner in
  let previous_edit_input = !Editor_state.last_edit_input_ms in
  let previous_ui_input = !Worker_events.last_ui_input_ms in
  let failures = ref [] in
  let verify label condition = if not condition then failures := label :: !failures in
  let queries = ref 0 in
  let now = 100000. in
  let with_page popup run =
    Editor_state.st := None;
    set_structure_gate_pending false;
    Editor_state.last_edit_input_ms := 0.;
    Worker_events.last_ui_input_ms := 0.;
    let store = Lui_store.create () in
    let backend = {backend_profile=profile MacOS GenericHost;
      apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
    let app = Lui_app.create backend Model.initial (fun model _ -> model)
      (fun context _ _ ->
        Editor_state.ensure context;
        let overlays = match popup with
          | None -> []
          | Some (id,cls) -> [Lui_elements.box ~accessibility_identifier:id ~style_class:cls []] in
        Lui_elements.column
          (List.init 1000 (fun _ -> Lui_elements.text ~value:"reload row" []) @ overlays)) in
    Native_embed.current_app := Some app;
    Fun.protect ~finally:(fun () ->
      ignore (Lui_app.dispose app);
      Native_embed.invalidate_stale_snapshots (Lui_app.runtime app)) (fun () ->
      ignore (Lui_app.start app); ignore (Lui_app.flush app);
      ignore (Native_embed.collect_elements ());
      run ())
  in
  Fun.protect ~finally:(fun () ->
    Native_embed.current_app := previous_app;
    Editor_state.st := previous_editor;
    Dom_ext.doc_elements_provider := previous_elements;
    Editor_state.structure_owner := previous_pending;
    Editor_state.last_edit_input_ms := previous_edit_input;
    Worker_events.last_ui_input_ms := previous_ui_input) (fun () ->
    Dom_ext.doc_elements_provider := (fun () -> incr queries; Native_embed.collect_elements ());
    with_page None (fun () ->
      let editor = Editor_state.mk_editing ~uuid:"reload-test-editor"
        ~buffer:"" ~base:"" ~scope:"main" () in
      let check_busy label ~editing ~pending ~edit_age ~pointer_age ~reload_age =
        Editor_state.set_silent (fun state ->
          {state with editing=(if editing then Some editor else None)});
        set_structure_gate_pending pending;
        Editor_state.last_edit_input_ms := now -. edit_age;
        Worker_events.last_ui_input_ms := now -. pointer_age;
        let queried = !queries and before = Gc.allocated_bytes () in
        for _=1 to 20 do
          verify (label ^ " must defer reload")
            (Worker_events.ui_busy ~now ~last_fire:(now -. reload_age))
        done;
        let allocated = (Gc.allocated_bytes () -. before) /. 20. in
        Printf.printf "native busy reload %s allocated %.0f bytes/check\n%!" label allocated;
        verify (label ^ " scans popup nodes despite an existing reload guard") (!queries=queried);
        verify (label ^ " allocates a document query despite an existing reload guard")
          (allocated <= 4096.)
      in
      check_busy "structure pending" ~editing:false ~pending:true
        ~edit_age:1000. ~pointer_age:1000. ~reload_age:9000.;
      check_busy "active typing" ~editing:true ~pending:false
        ~edit_age:1. ~pointer_age:1000. ~reload_age:9000.;
      check_busy "edit throttle" ~editing:true ~pending:false
        ~edit_age:1000. ~pointer_age:1000. ~reload_age:1.;
      check_busy "recent pointer" ~editing:true ~pending:false
        ~edit_age:1000. ~pointer_age:1. ~reload_age:9000.;
      Editor_state.last_edit_input_ms := now -. Worker_events.edit_input_idle_ms;
      Worker_events.last_ui_input_ms := now -. Worker_events.edit_input_idle_ms;
      verify "Expired interaction guards must allow an unobstructed reload"
        (not (Worker_events.ui_busy ~now ~last_fire:(now -. Worker_events.edit_reload_min_ms)));
      Editor_state.set_silent (fun state -> {state with editing=None});
      Worker_events.last_ui_input_ms := now;
      verify "Pointer activity without an editor must not throttle reload"
        (not (Worker_events.ui_busy ~now ~last_fire:now)));
    List.iter (fun popup -> with_page (Some popup) (fun () ->
      verify "An open popup must still block an otherwise idle reload"
        (Worker_events.ui_busy ~now ~last_fire:0.)))
      ["ui__ac",""; "reload-popup","cp__cmdk__modal";
       "reload-popup","ui__popover-content"; "reload-popup","ls-context-menu-content";
       "date-time-picker",""; "reload-popup","ls-editor-link-form";
       "reload-popup","ls-property-dialog"]);
  List.iter prerr_endline (List.rev !failures);
  check "Native reload deferral must preserve guards without redundant popup scans" (!failures=[]);
  print_endline "native reload deferral allocation: OK")

let () = match Sys.getenv_opt "LOGSEQ_NATIVE_LAYOUT_REPLAY" with
  | None -> ()
  | Some path ->
    let (store,width,height,scale,hidden_ids,anchor :
        Lui_store.t * float * float * float * int list * (float * float) option) =
      In_channel.with_open_bin path Marshal.from_channel in
    (if Sys.getenv_opt "LOGSEQ_NATIVE_REPLAY_TREE" = Some "1" then begin
      let depths = Hashtbl.create (Lui_store.node_count store) in
      let deepest = ref (0,0) in
      List.iter (fun id ->
        let depth = match Lui_store.parent store id with
          | None -> 0 | Some parent -> 1 + Hashtbl.find depths parent in
        Hashtbl.add depths id depth;
        if depth > fst !deepest then deepest := depth,id) (Lui_store.preorder store);
      let rec path id =
        Option.iter path (Lui_store.parent store id);
        Printf.eprintf "tree depth=%d kind=%s class=%s\n%!" (Hashtbl.find depths id)
          (Lui_store.kind store id)
          (Option.value (Lui_store.string_prop store id "style-class") ~default:"");
        List.iter (fun name -> Option.iter (fun value ->
          Printf.eprintf "  %s=%s\n%!" name (match value with Lui_protocol.StringValue s -> s | FloatValue f -> string_of_float f | IntValue i -> string_of_int i | _ -> "other"))
          (Lui_store.prop store id name))
          ["width";"height";"width-percent";"height-percent";"grow";"shrink";"padding";"gap";"align";"overflow"] in
      path (snd !deepest)
    end);
    let hidden_table = Hashtbl.create (List.length hidden_ids) in
    List.iter (fun id -> Hashtbl.add hidden_table id ()) hidden_ids;
    let scene = Lui_scene.create
      ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:512 ~h:512)
      ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:512 ~h:512) in
    let engine = Text_engine.create ~scene:(fun () -> scene)
      ~scale:(fun () -> scale) ~store:(fun () -> store) in
    let memo = Hashtbl.create 256 in
    let measure id text w _h =
      let w = Host_interaction.measure_width w in
      let key = id,text,w,scale in
      match Hashtbl.find_opt memo key with
      | Some result -> result
      | None ->
        let mw,mh = Text_engine.measure_text ~width:w engine id text in
        let result = Some (Text_engine.pad_size store id ~scale (mw,mh)) in
        Hashtbl.add memo key result;
        result in
    let allocation_samples = Hashtbl.create 128 in
    let sample (allocation : Gc.Memprof.allocation) =
      let stack = Printexc.raw_backtrace_to_string allocation.callstack in
      let old = Option.value (Hashtbl.find_opt allocation_samples stack) ~default:0 in
      Hashtbl.replace allocation_samples stack (old + allocation.n_samples);
      None in
    let profiler = match Sys.getenv_opt "LOGSEQ_NATIVE_REPLAY_ALLOC_PROFILE" with
      | None -> None
      | Some _ -> Some (Gc.Memprof.start ~sampling_rate:0.0001 ~callstack_size:14
        {Gc.Memprof.null_tracker with alloc_minor=sample; alloc_major=sample}) in
    let samples = Array.init 6 (fun _ ->
      let layout = Lui_layout.create () in
      let before = Gc.allocated_bytes () and started = Unix.gettimeofday () in
      Lui_layout.sync ~scale ~measure ~hidden:(Hashtbl.mem hidden_table)
        ?ctx_anchor:anchor ~width ~height layout store;
      let elapsed = (Unix.gettimeofday () -. started) *. 1000. in
      Printf.printf "captured layout: nodes=%d ms=%.3f allocated_bytes=%.0f\n%!"
        (Lui_store.node_count store) elapsed (Gc.allocated_bytes () -. before);
      elapsed) in
    Option.iter (fun profile ->
      Gc.Memprof.stop ();
      Gc.Memprof.discard profile;
      let rows = Hashtbl.fold (fun stack count rows -> (count,stack)::rows) allocation_samples []
        |> List.sort (fun (a,_) (b,_) -> Int.compare b a) in
      List.iteri (fun index (count,stack) -> if index < 25 then
        Printf.eprintf "allocation samples=%d\n%s\n%!" count stack) rows) profiler;
    Array.sort Float.compare samples;
    check "Captured native layout exceeds the 60 FPS editing budget"
      (samples.(5) <= 16.67)

let () = match Sys.getenv_opt "LOGSEQ_NATIVE_LAYOUT_TRACE_REPLAY" with
  | None -> ()
  | Some path ->
    let layout = Lui_layout.create () in
    let current_store = ref (Lui_store.create ()) in
    let hidden_ids = Hashtbl.create 16 in
    let hidden id = Hashtbl.mem hidden_ids id in
    let scene = Lui_scene.create
      ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:512 ~h:512)
      ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:512 ~h:512) in
    let scale_now = ref 2. in
    let engine = Text_engine.create ~scene:(fun () -> scene)
      ~scale:(fun () -> !scale_now) ~store:(fun () -> !current_store) in
    let memo = Hashtbl.create 256 in
    let measure id text width _ =
      let width = Host_interaction.measure_width width in
      let key = id,text,width,!scale_now in
      match Hashtbl.find_opt memo key with
      | Some result -> result
      | None ->
        let mw,mh = Text_engine.measure_text ~width engine id text in
        let result = Some (Text_engine.pad_size !current_store id ~scale:!scale_now (mw,mh)) in
        Hashtbl.add memo key result;
        result in
    In_channel.with_open_bin path (fun channel ->
      let previous = ref (-1) and frame = ref 0 in
      let rec replay () =
        match (Marshal.from_channel channel :
          Lui_store.t * float * float * float * int list * (float * float) option) with
        | store,width,height,scale,hidden_nodes,anchor ->
          incr frame;
          current_store := store; scale_now := scale;
          Hashtbl.reset memo; Hashtbl.reset hidden_ids;
          List.iter (fun id -> Hashtbl.add hidden_ids id ()) hidden_nodes;
          let ops = Lui_store.changes_since store !previous in
          Printf.printf "layout trace frame=%d revision=%d nodes=%d ops=%d\n%!"
            !frame (Lui_store.revision store) (Lui_store.node_count store)
            (match ops with None -> -1 | Some ops -> List.length ops);
          (try Lui_layout.sync ~scale ~measure ~hidden ?ctx_anchor:anchor
            ~width ~height layout store
           with error ->
             Option.iter (List.iter (fun op -> Printf.eprintf "%s\n%!"
               (Lui_wire.encode_op op))) ops;
             raise error);
          previous := Lui_store.revision store;
          replay ()
        | exception End_of_file -> () in
      replay ())


let () = with_test_entry (fun () ->
  let module W = Wire in
  let failures = ref [] in
  let expect message condition = if not condition then failures := Failure message :: !failures in
  let old_read = !Runtime.read_model and old_send = !Runtime.app_send
  and old_flush = !Runtime.app_flush and old_state = !Editor_state.st
  and old_page = !Runtime.current_page and old_journals = !Runtime.current_journals
  and old_route = !Runtime.current_route and old_hooks = !Subs.hooks in
  Fun.protect ~finally:(fun () ->
    Runtime.read_model := old_read; Runtime.app_send := old_send;
    Runtime.app_flush := old_flush; Editor_state.st := old_state;
    Runtime.current_page := old_page; Runtime.current_journals := old_journals;
    Runtime.current_route := old_route; Subs.hooks := old_hooks;
    Subs.clear_pending_deltas (); Page_delta.reset ()) (fun () ->
    List.iter (fun (journals,broadcast) -> try
      Page_delta.apply_queue := None;
      let scheduler = Signal.scheduler () in
      Editor_state.st := Some (Signal.state scheduler Editor_state.initial);
      Runtime.app_flush := (fun () -> Signal.stabilize scheduler);
      Page_delta.reset ();
      let first = { (Model.empty_block ~uuid:"first" ~title:"first" ~is_page:false)
        with Model.block_order = Some "a0" } in
      let pending = Model.empty_block ~uuid:"second" ~title:"" ~is_page:false in
      let summary = Option.get (Decode.page_of_summary
        (W.Map [W.Keyword "block/uuid",W.Uuid "page";
                W.Keyword "block/title",W.String "page"])) in
      let page = { summary with Model.page_blocks = [first;pending] } in
      let route = if journals then Model.Journals else Model.Page "page" in
      let model = ref {Model.initial with route;
        route_page=(if journals then None else Some page);
        journals=(if journals then [page] else [])} in
      Runtime.read_model := (fun () -> !model);
      Runtime.current_route := Some route;
      Runtime.current_page := (if journals then None else Some page);
      Runtime.current_journals := (if journals then [page] else []);
      Runtime.app_send := (function
        | Action.Page_loaded value ->
          model := {!model with Model.route_page=Some value};
          Runtime.current_page := Some value; true
        | Action.Journals_spliced values ->
          model := {!model with Model.journals=values};
          Runtime.current_journals := values; true
        | _ -> failwith "Unexpected action in optimistic splice regression");
      let current () = if journals then List.hd (!model).Model.journals
        else Option.get (!model).Model.route_page in
      let delta rev uuid order = W.Map
        [W.Keyword "rev",W.Int rev;
         W.Keyword "blocks",W.Map [W.Uuid uuid,W.Map
           [W.Keyword "block/uuid",W.Uuid uuid;
            W.Keyword "block/title",W.String "";
            W.Keyword "block/order",W.String order]];
         W.Keyword "deleted",W.Map [];
         W.Keyword "children",W.Map [W.Uuid "page",W.Map
           [W.Keyword "base-rev",W.Int (rev-1);
            W.Keyword "remove",W.Array [];
            W.Keyword "upsert",W.Array [W.Array [W.Uuid uuid;W.String order]]]]] in
      let errors = ref [] in
      let hold = ref true and release = ref None and reloads = ref 0 in
      let publish page =
        model := {!model with Model.route_page=Some page};
        Runtime.current_page := Some page in
      let publish_journals pages =
        model := {!model with Model.journals=pages};
        Runtime.current_journals := pages in
      Subs.install_hooks
        { reload=(fun () -> incr reloads);
          refresh_page_side=(fun _ -> ()); prune_overrides=(fun _ -> ());
          invalidate_pull_uuids=(fun _ -> ()); invalidate_pull_caches=(fun () -> ());
          fire_db_hooks=(fun _ -> ()); ui_busy=(fun ~now:_ ~last_fire:_ -> false);
          schedule=(fun _ -> ()); publish_page=publish; publish_journals;
          refetch_page=(fun _ -> failwith "Unexpected refetch in optimistic splice");
          resync_editing=(fun () -> ());
          helpers_of=(fun _ ->
            { Page_delta.resolve=(fun blocks ->
                if !hold then begin
                  hold := false;
                  let task,resolve,_ = Ui_task.pending () in
                  release := Some (fun () -> resolve blocks); task
                end else Ui_task.resolve blocks);
              fill_embeds=Ui_task.resolve; merge_collapsed=(fun _ _ -> ());
              refresh_page_fields=Ui_task.resolve }) };
      let complete () =
        Option.iter (fun resolve -> release := None; resolve ()) !release;
        Host.drain () in
      let start value =
        let task = if broadcast then begin
          Subs.pending_deltas := [value];
          Subs.pending_unknown_delta := false;
          Subs.pending_apply_template := false;
          Subs_state.promise_of_task (Subs.apply_pending ())
        end else
          Outliner_ops.refresh_via_delta (Some (W.Map [W.Keyword "delta",value])) in
        ignore (Js.Promise.catch (fun error -> errors := error :: !errors;
          Js.Promise.resolve ()) task) in
      start (delta 1 "second" "a1");
      check "Splice must be pending while optimistic input arrives"
        (not (Page_delta.already_applied 1));
      let later = Model.empty_block ~uuid:"third" ~title:"" ~is_page:false in
      let optimistic = Option.get (Model.split_insert (current ()) ~uuid:"second"
        ~before:"" ~new_block:later ~sibling:true) in
      if journals then begin
        model := {!model with Model.journals=[optimistic]};
        Runtime.current_journals := [optimistic]
      end else begin
        model := {!model with Model.route_page=Some optimistic};
        Runtime.current_page := Some optimistic
      end;
      Editor_state.set (fun state -> {state with Editor_state.editing=Some
        (Editor_state.mk_editing ~uuid:"third" ~buffer:"unsaved" ~scope:"main"
          ~base:"" ())});
      complete ();
      start (delta 2 "third" "a2");
      Host.drain ();
      List.iter (fun error -> raise error) !errors;
      let blocks = (current ()).Model.page_blocks in
      expect ((if broadcast then "Broadcast " else "Operation ") ^
        (if journals then "journals" else "page") ^
        " splice lost an Enter commit during optimistic input")
        (List.map (fun (block:Model.block) -> block.block_uuid,block.block_order) blocks
          = [Some "first",Some "a0";Some "second",Some "a1";Some "third",Some "a2"]);
      expect "Splice must preserve the latest editor and its unsaved input"
        (match Editor_state.editing () with Some edit -> edit.uuid="third" && edit.buffer="unsaved"
         | None -> false);
      Page_delta.apply_queue := None;
      Page_delta.reset ();
      hold := true;
      start (delta 3 "second" "a1");
      Page_delta.reset ();
      let loaded = { (current ()) with Model.page_title="reloaded" } in
      if journals then begin
        model := {!model with Model.journals=[loaded]};
        Runtime.current_journals := [loaded]
      end else begin
        model := {!model with Model.route_page=Some loaded};
        Runtime.current_page := Some loaded
      end;
      complete ();
      expect "Successful splices must not reload the route" (!reloads = 0);
      List.iter (fun error -> raise error) !errors;
      expect "An invalidated splice must not publish over a fresh load" (current () == loaded);
      expect "An invalidated splice must not mark its revision applied"
        (not (Page_delta.already_applied 3));
      if journals && broadcast then begin
        let title_delta rev title = W.Map
          [W.Keyword "rev", W.Int rev;
           W.Keyword "blocks", W.Map [W.Uuid "first", W.Map
             [W.Keyword "block/uuid", W.Uuid "first";
              W.Keyword "block/title", W.String title;
              W.Keyword "block/order", W.String "a0"]];
           W.Keyword "deleted", W.Map [];
           W.Keyword "children", W.Map []] in
        let latest_title = "alpha  bravoycharlie  delta" in
        let undo = title_delta 4 "alpha  bravo\ncharlie  delta" in
        let save = title_delta 5 latest_title in
        Subs.on_db_changes (W.Map [W.Keyword "delta", undo]);
        Page_delta.stash_deferred save;
        Subs.on_db_changes (W.Map [W.Keyword "delta", save]);
        ignore (Subs.apply_pending ());
        Host.drain ();
        expect "A pending Undo broadcast must not rewind a newer deferred save"
          ((List.hd (current ()).Model.page_blocks).Model.block_title = latest_title)
      end
    with error -> failures := error :: !failures) [true,false;false,false;true,true;false,true];
    List.iter (fun error -> prerr_endline (Printexc.to_string error)) (List.rev !failures);
    if !failures <> [] then failwith "Optimistic Enter commit ordering failed"));
  print_endline "native optimistic Enter commit ordering: OK"

let () =
  with_test_entry (fun () ->
      let module A = Lui_window.Assembly in
      let module W = Lui_window in
      let run scale width height =
        let marker = ref 0 in
        let marker_color = Lui_scene.color 219 17 71 255 in
        let painted = ref [] in
        let surface =
          A.create
            ~layout:(module Lui_layout)
            ~scale_cell:(ref scale)
            ~text:
              {
                measure = (fun _ text -> (float (String.length text * 14), 32.));
                text_ops =
                  (fun id rect _ _ ->
                    if id = !marker then
                      Host_interaction.caret_ops ~scale ~color:marker_color rect
                    else []);
                hit_text = (fun _ _ ~lx:_ ~ly:_ ~lw:_ ~lh:_ -> 0);
                caret_ops =
                  (fun _ _ ~lw:_ ~lh:_ ->
                    {
                      W.Ui.c_before = Fun.id;
                      c_after = Fun.id;
                      c_up = Fun.id;
                      c_down = Fun.id;
                      c_rect = (fun _ -> (0., 0., 32.));
                    });
              }
            ~renderer:
              {
                name = "menu-test";
                render =
                  (fun scene ->
                    painted := scene.Lui_scene.ops;
                    Bytes.empty);
              }
            ~width ~height ()
        in
        let host = A.host surface and store = A.store surface in
        let app =
          Lui_app.create
            (Lui_host.backend host (profile MacOS GenericHost))
            ()
            (fun () () -> ())
            (fun ctx _ _ ->
              let label = Signal.state ctx.Lui_ui.ui_scheduler "English" in
              Lui_elements.dialog ~width:560 ~height:400
                [
                  Lui_elements.scroll ~height:368
                    [
                      Lui_elements.column ~padding:16
                        [
                          Lui_elements.spacer ~height:180 [];
                          Settings_view.lang_trigger ~ctx ~key:"menu-viewport"
                            ~height:32 ~st:label;
                        ];
                    ];
                ])
        in
        ignore (Lui_app.start app);
        ignore (Lui_app.flush app);
        let trigger =
          List.find
            (fun id -> Lui_store.kind store id = "select")
            (Lui_store.preorder store)
        in
        ignore (Lui_app.dispatch_event app (Press trigger));
        ignore (Lui_app.flush app);
        ignore (A.store_changed surface);
        let menu =
          List.find
            (fun id -> Lui_store.kind store id = "dropdown-menu")
            (Lui_store.preorder store)
        in
        let items = Lui_store.children store menu in
        let last = Lui_store.node_id (List.hd (List.rev items)) in
        marker := last;
        ignore (A.repaint surface);
        let rect = W.Rects.get (A.rects surface) menu in
        Printf.printf
          "native language menu initial rect=%.1f,%.1f %.1fx%.1f\n%!" rect.x
          rect.y rect.w rect.h;
        check "Language menu must remain inside the viewport"
          (rect.x >= 0. && rect.y >= 0.
          && rect.x +. rect.w <= float width
          && rect.y +. rect.h <= float height);
        check "Language menu must respect its viewport limit and collision padding"
          (rect.h <= float height -. 10. *. scale);
        let key input =
          A.handle surface (W.Input.Key_down (input, W.Input.mods_none, false))
        in
        ignore (key W.Input.End);
        check "The actual select menu does not navigate to its final option"
          (W.Ui.hl_item (A.ui surface) = last);
        ignore (A.repaint surface);
        let final = W.Rects.get (A.rects surface) last in
        check "Keyboard navigation leaves the selected language offscreen"
          (final.y >= rect.y && final.y +. final.h <= rect.y +. rect.h);
        let activation = key W.Input.Return in
        check "Select keyboard activation does not target its final option once"
          (List.length
             (List.filter
                (function W.Dispatch (Press id) -> id = last | _ -> false)
                activation)
          = 1);
        check "Select keyboard activation uses the visible logical coordinates"
          (List.exists
             (function
               | W.Dispatch (PressDetail (id, detail)) when id = last ->
                   detail.x >= final.x /. scale
                   && detail.x <= (final.x +. final.w) /. scale
                   && detail.y >= final.y /. scale
                   && detail.y <= (final.y +. final.h) /. scale
               | _ -> false)
             activation);
        ignore (key W.Input.Home);
        check "The actual select menu does not return to its first option"
          (W.Ui.hl_item (A.ui surface) = Lui_store.node_id (List.hd items));
        ignore (A.repaint surface);
        let shift =
          Host_interaction.scroll_shifts
            ~store:(fun () -> store)
            ~scroll_epoch:(fun () -> W.Ui.scroll_epoch (A.ui surface))
            ~scroll_x:(W.Ui.scroll_offset_x (A.ui surface))
            ~scroll_y:(W.Ui.scroll_offset (A.ui surface))
        in
        ignore (shift last);
        let x = (rect.x +. (rect.w /. 2.)) /. scale
        and y = (rect.y +. (rect.h /. 2.)) /. scale in
        let unscrolled_last = W.Rects.get (A.rects surface) last in
        let overflows = unscrolled_last.y +. unscrolled_last.h > rect.y +. rect.h in
        ignore (A.handle surface (W.Input.Move (x, y)));
        ignore (A.handle surface (W.Input.Wheel (0., -2000.)));
        ignore (A.repaint surface);
        check "Language menu scrolling must match its actual overflow"
          ((W.Ui.scroll_offset (A.ui surface) menu > 0.) = overflows);
        let _, shift_y = shift last in
        check
          "Retained application paint callbacks must observe the current menu \
           scroll offset"
          (shift_y = W.Ui.scroll_offset (A.ui surface) menu);
        let final = W.Rects.get (A.rects surface) last in
        Printf.printf
          "native language menu rect=%.1f,%.1f %.1fx%.1f final=%.1f,%.1f \
           %.1fx%.1f offset=%.1f hit=%b\n\
           %!"
          rect.x rect.y rect.w rect.h final.x final.y final.w final.h
          (W.Ui.scroll_offset (A.ui surface) menu)
          (List.mem last
             (W.hit_path store (A.rects surface)
                ~x:(final.x +. (final.w /. 2.))
                ~y:(final.y +. (final.h /. 2.))));
        check
          "The final language option must be visible and hit-testable after \
           scrolling"
          (final.h > 0. && final.y >= rect.y
          && final.y +. final.h <= rect.y +. rect.h
          && List.mem last
               (W.hit_path store (A.rects surface)
                  ~x:(final.x +. (final.w /. 2.))
                  ~y:(final.y +. (final.h /. 2.))));
        check
          "Scrolling must paint the final language option at its visible hit \
           rectangle"
          (List.exists
             (function
               | Lui_scene.Fill fill ->
                   fill.fcolor = marker_color && fill.frect.y = final.y
               | _ -> false)
             !painted);
        let main_rects = W.Rects.create () in
        Host_interaction.refresh_rects ~store ~base:(A.engine_rect surface)
          ~scroll_x:(W.Ui.scroll_offset_x (A.ui surface))
          ~scroll_y:(W.Ui.scroll_offset (A.ui surface))
          main_rects;
        check
          "The main application hit mirror must preserve popup options outside \
           the dialog scroll clip"
          (List.mem last
             (W.hit_path store main_rects
                ~x:(final.x +. (final.w /. 2.))
                ~y:(final.y +. (final.h /. 2.))));
        ignore (Lui_app.dispose app);
        print_endline "native language menu viewport and scrolling: OK"
      in
      List.iter
        (fun (scale, width, height) -> run scale width height)
        [ (1., 1440, 932); (2., 2880, 1864); (1., 640, 300); (2., 1280, 600) ])

let () =
  let store = Lui_store.create () in
  List.iteri
    (fun i kind ->
      let id = 810000 + i in
      Lui_store.apply_op store (CreateNode (id, kind));
      List.iter
        (fun scale ->
          let r = Lui_scene.rect 0. 0. 16. 16. in
          let image = Host_icons.image_of ~hooks:icon_hooks store scale id r in
          check "Native select must resolve its intrinsic chevron"
            (Option.is_some image);
          let image = Option.get image in
          check "Native select chevron must rasterize at the backing scale"
            (image.iw = int_of_float (16. *. scale)
            && image.ih = int_of_float (16. *. scale));
          check "Native select chevron must contain visible stroke pixels"
            (let visible = ref false in
             for p = 0 to (image.iw * image.ih) - 1 do
               if Bytes.get image.ipix ((p * 4) + 3) <> '\000' then
                 visible := true
             done;
             !visible);
          check "Native select chevron must reuse its cached image"
            (Option.get (Host_icons.image_of ~hooks:icon_hooks store scale id r) == image))
        [ 1.; 2. ])
    [ Select; Combobox ];
  Lui_store.apply_op store (CreateNode (810002, Text));
  check "Ordinary text must not acquire an intrinsic select icon"
    (Host_icons.image_of ~hooks:icon_hooks store 1. 810002 (Lui_scene.rect 0. 0. 16. 16.) = None);
  print_endline "native intrinsic select icons: OK"

let () =
  let old_mode = !Theme_vars.mode in
  let old_light = Hashtbl.copy Theme_vars.light_vars
  and old_dark = Hashtbl.copy Theme_vars.dark_vars
  and old_light_overrides = Hashtbl.copy Theme_vars.light_overrides
  and old_dark_overrides = Hashtbl.copy Theme_vars.dark_overrides in
  let restore table saved =
    Hashtbl.reset table;
    Hashtbl.iter (Hashtbl.replace table) saved
  in
  Fun.protect
    ~finally:(fun () ->
      restore Theme_vars.light_vars old_light;
      restore Theme_vars.dark_vars old_dark;
      restore Theme_vars.light_overrides old_light_overrides;
      restore Theme_vars.dark_overrides old_dark_overrides;
      Theme_vars.set_dark (old_mode = Lui_theme.Dark))
    (fun () ->
      Theme_vars.set_dark false;
      List.iter
        (fun (name, value) -> Theme_vars.set_var name value)
        [
          ("--test-rgb", "18 52 86");
          ("--test-hsl", "0 0% 100%");
          ("--test-alpha", "25%");
          ("--test-alias", "var(--test-rgb)");
          ("--test-color", "#12345680");
          ("--test-cycle-a", "var(--test-cycle-b)");
          ("--test-cycle-b", "var(--test-cycle-a)");
        ];
      List.iter
        (fun (css, expected) ->
          check
            ("Native CSS color substitution: " ^ css)
            (Theme_vars.color_of css = expected))
        [
          ("rgb(var(--test-rgb) / 0.5)", Some (Lui_scene.color 18 52 86 128));
          ("rgb(var(--test-rgb) / 0%)", Some (Lui_scene.color 18 52 86 0));
          ("rgb(var(--test-rgb) / 100%)", Some (Lui_scene.color 18 52 86 255));
          ("rgb(var(--test-rgb))", Some (Lui_scene.color 18 52 86 255));
          ( "rgb(var(--test-alias) / var(--test-alpha))",
            Some (Lui_scene.color 18 52 86 64) );
          ("hsl(var(--test-hsl) / 50%)", Some (Lui_scene.color 255 255 255 128));
          ( "rgb(var(--test-missing, 18 52 86) / .5)",
            Some (Lui_scene.color 18 52 86 128) );
          ( "hsl(var(--test-missing, var(--test-hsl)) / .5)",
            Some (Lui_scene.color 255 255 255 128) );
          ("var(--test-color)", Some (Lui_scene.color 18 52 86 128));
          ("rgb(var(--test-color))", None);
          ("hsl(var(--test-color) / 50%)", None);
          ("hsl(var(--test-missing))", None);
          ("hsl(var(--test-cycle-a))", None);
        ];
      List.iter
        (fun css ->
          check
            ("Malformed CSS is rejected without throwing: " ^ css)
            (try Theme_vars.color_of css = None
             with Invalid_argument _ -> false))
        [ "var()"; "hsl(var())"; "rgb(var(--test-rgb)" ];
      List.iter
        (fun (mode, name, background, border) ->
          let snapshot = Ui_theme.snapshot mode in
          Theme_vars.install_snapshot
            (Yojson.Safe.to_string
               (`Assoc
                  [
                    ("mode", `String name);
                    ( "vars",
                      `Assoc
                        (List.map
                           (fun (key, value) -> (key, `String value))
                           snapshot.vars) );
                  ]));
          Theme_vars.set_dark (mode = Ui_theme.Dark);
          let channels = List.filter (fun (key, _) ->
              String.starts_with ~prefix:"--rx-" key
              && String.ends_with ~suffix:"-hsl" key)
              (Ui_theme.css_palette mode ~accent:"logseq").root in
          check "Native palette contains the complete generated channel table"
            (List.length channels >= 300);
          List.iter (fun (key, _) ->
              let color_key = String.sub key 0 (String.length key - 4) in
              let full = Theme_vars.color_of ("var(" ^ color_key ^ ")") in
              check ("Native palette resolves " ^ key)
                (Option.is_some full
                 && Theme_vars.color_of ("hsl(var(" ^ key ^ "))") = full))
            channels;
          check
            "Native modal scrim uses the active background at ninety percent"
            (Theme_vars.color_of "scrim"
            = Some { background with Lui_scene.a = 230 });
          check "Native modal border matches the CSS channel color"
            (Theme_vars.color_of "hsl(var(--border))" = Some border))
        [
          ( Ui_theme.Light,
            "light",
            Lui_scene.color 255 255 255 255,
            Lui_scene.color 235 234 235 255 );
          ( Ui_theme.Dark,
            "dark",
            Lui_scene.color 0 45 56 255,
            Lui_scene.color 0 57 71 255 );
        ]);
  print_endline "native CSS color substitution and modal backdrop: OK"

let () =
  let property name =
    match
      List.find_opt
        (fun p -> Lui_wire_schema.property_name p = name)
        Lui_wire_schema.all_properties
    with
    | Some p -> p
    | None -> failwith ("Missing typed property: " ^ name)
  in
  List.iter
    (fun scale ->
      let store = Lui_store.create () in
      let scene =
        Lui_scene.create
          ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:128 ~h:128)
          ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:128 ~h:128)
      in
      let engine =
        Text_engine.create
          ~scene:(fun () -> scene)
          ~scale:(fun () -> scale)
          ~store:(fun () -> store)
      in
      let apply ops = List.iter (Lui_store.apply_op store) ops in
      let left = property "padding-left"
      and right = property "padding-right"
      and top = property "padding-top"
      and bottom = property "padding-bottom" in
      apply
        [
          CreateNode (830001, SearchField);
          SetProp (830001, FontSize, StringValue "14px");
          SetProp (830001, LineHeight, StringValue "20px");
          SetProp (830001, TextValue, StringValue "Undo");
          SetProp (830001, PaddingValue, IntValue 5);
          SetProp (830001, PaddingHorizontal, IntValue 10);
          SetProp (830001, PaddingVertical, IntValue 6);
        ];
      let region =
        Lui_scene.rect (100. *. scale) (200. *. scale) (200. *. scale)
          (60. *. scale)
      in
      let expect ~measured:(ml, mt, mr, mb) l t r b =
        let layout, x, y =
          Text_engine.text_layout engine 830001 region "Undo"
        in
        check "Native search text ignores its left inset"
          (x -. region.x = l *. scale);
        check "Native search text ignores asymmetric vertical padding"
          (abs_float
             (y -. region.y
             -. (region.h -. (layout.lay_height *. scale) +. ((t -. b) *. scale))
                /. 2.)
          < 0.01);
        let w, h = Text_engine.measure store 830001 ~scale in
        check "Native field content measurement duplicates horizontal layout padding"
          (abs_float (w -. ((layout.lay_width +. ml +. mr) *. scale)) < 0.01);
        check "Native field content measurement duplicates vertical layout padding"
          (abs_float (h -. ((layout.lay_height +. mt +. mb) *. scale)) < 0.01)
      in
      expect ~measured:(0., 0., 0., 0.) 10. 6. 10. 6.;
      apply
        [
          SetProp (830001, left, IntValue 28);
          SetProp (830001, right, IntValue 8);
          SetProp (830001, top, IntValue 3);
          SetProp (830001, bottom, IntValue 9);
        ];
      expect ~measured:(0., 0., 0., 0.) 28. 3. 8. 9.;
      apply
        [
          SetProp (830001, left, IntValue 0);
          SetProp (830001, bottom, IntValue 0);
        ];
      expect ~measured:(0., 0., 0., 0.) 0. 3. 8. 0.;
      apply
        [
          RemoveProp (830001, left);
          RemoveProp (830001, right);
          RemoveProp (830001, top);
          RemoveProp (830001, bottom);
        ];
      expect ~measured:(0., 0., 0., 0.) 10. 6. 10. 6.;
      apply [RemoveProp (830001, PaddingValue);
             RemoveProp (830001, PaddingHorizontal);
             RemoveProp (830001, PaddingVertical)];
      expect ~measured:(12., 8., 12., 8.) 12. 8. 12. 8.;
      apply [SetProp (830001, BorderWidth, StringValue "1 2 3 4")];
      expect ~measured:(12., 8., 12., 8.) 16. 9. 14. 11.;
      apply [SetProp (830001, BorderWidth, IntValue 0)];
      expect ~measured:(12., 8., 12., 8.) 12. 8. 12. 8.)
    [ 1.; 2. ];
  print_endline "native text padding edges: OK"

let () =
  let errors = ref [] in
  List.iter
    (fun scale ->
      List.iter
        (fun width ->
          List.iter
            (fun (height, pad_left, borderless) ->
              List.iter
                (fun trailing ->
                  let host_cell = ref None in
                  let engine =
                    lazy
                      (Text_engine.create
                         ~scene:(fun () ->
                           Lui_host.scene (Option.get !host_cell))
                         ~scale:(fun () -> scale)
                         ~store:(fun () ->
                           Lui_host.store (Option.get !host_cell)))
                  in
                  let host =
                    Lui_host.create ~hooks:Lui_paint.default_hooks
                      ~layout:(module Lui_layout)
                      ~measure:(fun id _text _w _h ->
                        Some
                          (Text_engine.measure
                             (Lui_host.store (Option.get !host_cell))
                             id ~scale))
                      ~renderer:
                        {
                          Lui_host.name = "search-row-test";
                          render = (fun _ -> Bytes.empty);
                        }
                      ~width:(int_of_float (width *. scale))
                      ~height:(int_of_float (80. *. scale))
                      ~scale ()
                  in
                  host_cell := Some host;
                  let app =
                    Lui_app.create
                      (Lui_host.backend host (profile MacOS GenericHost))
                      ()
                      (fun () () -> ())
                      (fun context _ _ ->
                        let value =
                          Signal.state context.Lui_ui.ui_scheduler "Undo"
                        in
                        Lui_elements.column ~width:(int_of_float width)
                          [
                            Ui_components.search_row ~key:"shared-search"
                              ~height ~pad_left ~borderless
                              ~background:"#f0f0f0" ~placeholder:"Search"
                              ~text_signal:(Signal.value value)
                              ~on_text:(fun text ->
                                Runtime.signal_set value text)
                              ~trailing:
                                (if trailing then
                                   [
                                     Lui_elements.button ~width:20 ~min_width:0
                                       ~padding:0 ~text:"x" [];
                                   ]
                                 else [])
                              ();
                          ])
                  in
                  Fun.protect
                    ~finally:(fun () -> ignore (Lui_app.dispose app))
                    (fun () ->
                      ignore (Lui_app.start app);
                      ignore (Lui_app.flush app);
                      ignore (Lui_host.repaint host);
                      let store = Lui_host.store host in
                      let field =
                        List.find
                          (fun id -> Lui_store.kind store id = "search-field")
                          (Lui_store.preorder store)
                      in
                      let rect id = Option.get (Lui_host.layout_rect host id) in
                      let field_rect = rect field in
                      let label =
                        Printf.sprintf
                          "search-row scale=%.0f width=%.0f height=%d \
                           trailing=%b"
                          scale width height trailing
                      in
                      let expect text condition =
                        if not condition then
                          errors := (label ^ ": " ^ text) :: !errors
                      in
                      let paint () =
                        let hooks =
                          {
                            Lui_paint.default_hooks with
                            Lui_paint.layout =
                              (fun id -> Lui_paint.placement_of_rect (rect id));
                            text_ops = Text_engine.text_ops (Lazy.force engine);
                            image_of =
                              (fun id ->
                                Host_icons.image_of ~hooks:icon_hooks store scale id (rect id));
                            image_in =
                              (fun id region ->
                                Host_icons.image_of ~hooks:icon_hooks store scale id region);
                          }
                        in
                        let scene = Lui_host.scene host in
                        Lui_paint.paint hooks store scene
                          ~width:(int_of_float (width *. scale))
                          ~height:(int_of_float (80. *. scale))
                          ~scale
                          ~clear:(Lui_scene.color 255 255 255 255);
                        scene
                      in
                      let scene = paint () in
                      let images =
                        List.filter_map
                          (function
                            | Lui_scene.Image image -> Some image.irect2
                            | _ -> None)
                          scene.ops
                      in
                      expect "missing or duplicate search image"
                        (List.length images = 1);
                      List.iter
                        (fun (image : Lui_scene.rect) ->
                          expect "image extends outside its field"
                            (image.w > 0. && image.h > 0.
                           && image.x >= field_rect.x && image.y >= field_rect.y
                            && image.x +. image.w
                               <= field_rect.x +. field_rect.w
                            && image.y +. image.h
                               <= field_rect.y +. field_rect.h);
                          expect
                            "search image is not vertically centered in its \
                             field"
                            (abs_float
                               (image.y +. (image.h /. 2.) -. field_rect.y
                              -. (field_rect.h /. 2.))
                            <= 0.5);
                          let seen = ref false in
                          let covered =
                            List.exists
                              (function
                                | Lui_scene.Image op when op.irect2 = image ->
                                    seen := true;
                                    false
                                | Lui_scene.Fill op when !seen ->
                                    op.fcolor.a = 255 && op.fopacity = 1.
                                    && op.frect.x <= image.x
                                    && op.frect.y <= image.y
                                    && op.frect.x +. op.frect.w
                                       >= image.x +. image.w
                                    && op.frect.y +. op.frect.h
                                       >= image.y +. image.h
                                | _ -> false)
                              scene.ops
                          in
                          expect "field background covers its search image"
                            (not covered))
                        images;
                      let expect_origin text =
                        let _, x, _ =
                          Text_engine.text_layout (Lazy.force engine) field
                            (rect field) text
                        in
                        let border = if borderless then 0. else 1. in
                        expect "text origin must include its border and icon padding"
                          (x -. (rect field).x = (float pad_left +. border) *. scale)
                      in
                      expect_origin "Undo";
                      ignore
                        (Lui_app.dispatch_event app
                           (TextChanged (field, "Repeated typing")));
                      ignore (Lui_app.flush app);
                      ignore (Lui_host.repaint host);
                      expect "typing is not delivered through the shared field"
                        (Lui_store.string_prop store field "text"
                        = Some "Repeated typing");
                      expect_origin "Repeated typing"))
                [ false; true ])
            [ (26, 28, false); (28, 28, false); (32, 32, true) ])
        [ 160.; 320. ])
    [ 1.; 2. ];
  List.iter prerr_endline (List.rev !errors);
  check "Shared native search fields across caller sizes and backing scales"
    (!errors = []);
  print_endline "native shared search fields: OK"

let () = with_test_entry (fun () ->
  let host = Lui_host.create ~hooks:Lui_paint.default_hooks
    ~layout:(module Lui_layout) ~measure:(fun _ _ _ _ -> Some (80.,20.))
    ~renderer:{Lui_host.name="search-tooltip-test";render=(fun _ -> Bytes.empty)}
    ~width:800 ~height:600 ~scale:1. () in
  let app = Lui_app.create (Lui_host.backend host (profile MacOS GenericHost)) ()
    (fun () () -> ()) (fun _ _ _ -> Chrome.search_btn ()) in
  ignore (Lui_app.start app);ignore (Lui_app.flush app);
  let button = List.find (fun id -> Lui_store.kind (Lui_host.store host) id="button")
    (Lui_store.preorder (Lui_host.store host)) in
  let el = Ui_dom_native.el_of (Native_embed.ext_snapshot (Lui_app.runtime app) button) in
  let actual = el.Ui_services.attr "data-tooltip-keys" in
  ignore (Lui_app.dispose app);
  check "Native Search tooltip omits its default shortcut keycaps"
    (actual=Some (if Ui_services.env_is_mac () then "⌘ K" else "Ctrl K"));
  print_endline "native search tooltip shortcut: OK")

let () =
  with_test_entry (fun () ->
      let module A = Lui_window.Assembly in
      let module W = Lui_window in
      let old_theme_mode = !Theme_vars.mode in
      let old_light_vars = Hashtbl.copy Theme_vars.light_vars in
      let snapshot = Ui_theme.snapshot Ui_theme.Light in
      Theme_vars.install_snapshot
        (Yojson.Safe.to_string
           (`Assoc
              [
                ("mode", `String "light");
                ( "vars",
                  `Assoc
                    (List.map
                       (fun (key, value) -> (key, `String value))
                       snapshot.vars) );
              ]));
      Theme_vars.set_dark false;
      let old_settings = !Settings_state.st and old_worker = !Runtime.worker in
      Runtime.worker :=
        Some
          {
            Worker_client.invoke_fn =
              (fun name _ ->
                match name with
                | "thread-api/get-file-content" | "thread-api/pull" ->
                    Js.Promise.resolve Wire.Nil
                | _ -> failwith ("Unexpected settings fixture request: " ^ name));
            on_message = (fun _ _ -> ());
            dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ());
          };
      let old_width = Host.inner_width ()
      and old_height = Host.inner_height () in
      Settings_state.st := None;
      Host.set_window_size 1440. 932.;
      let surface_cell = ref None in
      let engine =
        lazy
          (Text_engine.create
             ~scene:(fun () ->
               Lui_host.scene (A.host (Option.get !surface_cell)))
             ~scale:(fun () -> 2.)
             ~store:(fun () -> A.store (Option.get !surface_cell)))
      in
      let surface =
        A.create
          ~layout:(module Lui_layout)
          ~scale_cell:(ref 2.)
          ~text:
            {
              measure =
                (fun id value ->
                  Text_engine.measure_text (Lazy.force engine) id value);
              text_ops =
                (fun id rect color value ->
                  Text_engine.text_ops (Lazy.force engine) id rect color value);
              hit_text = (fun _ _ ~lx:_ ~ly:_ ~lw:_ ~lh:_ -> 0);
              caret_ops =
                (fun _ _ ~lw:_ ~lh:_ ->
                  {
                    W.Ui.c_before = Fun.id;
                    c_after = Fun.id;
                    c_up = Fun.id;
                    c_down = Fun.id;
                    c_rect = (fun _ -> (0., 0., 32.));
                  });
            }
          ~renderer:
            { name = "settings-layout"; render = (fun _ -> Bytes.empty) }
          ~width:2880 ~height:1864 ()
      in
      surface_cell := Some surface;
      let host = A.host surface and store = A.store surface in
      let registry = Lui_extension.registry () in
      Logseq_el.register_all registry;Logseq_katex.register registry;
      Logseq_codemirror.register registry;
      let app =
        Lui_app.create_with_extensions
          (Lui_host.backend host (profile MacOS GenericHost))
          registry Model.initial
          (fun model _ -> model)
          (fun _ model _ ->
            Ui_components.with_props
              [
                Ui_components.Prop.font_size "1rem";
                Ui_components.Prop.font_family "Inter";
                Ui_components.Prop.line_height "1.5";
              ]
              (Lui_elements.column
                 [ Dialogs_view.dialog_view "settings" model ]))
      in
      Fun.protect
        ~finally:(fun () ->
          ignore (Lui_app.dispose app);
          Theme_vars.install_snapshot
            (Yojson.Safe.to_string
               (`Assoc
                  [
                    ("mode", `String "light");
                    ( "vars",
                      `Assoc
                        (Hashtbl.fold
                           (fun key value entries ->
                             (key, `String value) :: entries)
                           old_light_vars []) );
                  ]));
          Theme_vars.set_dark (old_theme_mode = Lui_theme.Dark);
          Settings_state.st := old_settings;
          Runtime.worker := old_worker;
          Host.set_window_size old_width old_height)
        (fun () ->
          ignore (Lui_app.start app);
          ignore (Lui_app.flush app);
          ignore (A.store_changed surface);
          ignore (A.repaint surface);
          let nodes = Lui_store.preorder store in
          let has_class id name =
            match Lui_store.string_prop store id "style-class" with
            | Some cls -> List.mem name (String.split_on_char ' ' cls)
            | None -> false
          in
          let find_class name = List.find (fun id -> has_class id name) nodes in
          let rect = W.Rects.get (A.rects surface) in
          let errors = ref [] in
          let expect message condition =
            if not condition then errors := message :: !errors
          in
          let dialog =
            List.find (fun id -> Lui_store.kind store id = "dialog") nodes
          in
          let inner = find_class "cp__settings-inner" in
          Printf.printf "settings dialog %.2fx%.2f inner %.2fx%.2f\n%!"
            (rect dialog).w (rect dialog).h (rect inner).w (rect inner).h;
          (* Native layout snaps the viewport fraction to physical pixels. *)
          expect
            "Settings content must occupy 75 percent of the viewport height"
            (abs_float ((rect inner).h -. 1398.) <= 1.);
          expect "Settings chrome must include its one-point border in layout"
            ((rect inner).x = (rect dialog).x +. 2. && (rect inner).w = 2044.);
          let pane = find_class "panel-wrap" in
          let swatch = List.find (fun id ->
            Lui_store.string_prop store id "accessibility-identifier"=Some "accent-orange") nodes in
          let dot = List.find (fun id ->
            Lui_store.string_prop store id "background"=Some "var(--rx-orange-09)")
            (Lui_store.preorder ~root:swatch store) in
          List.iter (fun hovered ->
            let scene = Lui_host.scene host in
            Lui_paint.paint {icon_hooks with
              layout=(fun id -> Lui_paint.placement_of_rect (rect id));
              state_of=(fun id -> if id=swatch then
                {Lui_paint.state_neutral with hovered} else Lui_paint.state_neutral)}
              store scene ~width:2880 ~height:1864 ~scale:2.
              ~clear:(Lui_scene.color 255 255 255 255);
            expect "Accent swatches must retain their hue on hover"
              (List.exists (function Lui_scene.Fill fill ->
                fill.frect=rect dot
                && Some fill.fcolor=Theme_vars.color_of "var(--rx-orange-09)"
                | _ -> false) scene.ops)) [false;true];
          expect "Pressing a swatch must preserve its reference opacity"
            ((Lui_paint.resolve_style store swatch
                {Lui_paint.state_neutral with hovered=true;pressed=true}).rs_opacity=1.);
          let changelog = find_class "fade-link" in
          List.iter (fun hovered ->
            let state = {Lui_paint.state_neutral with hovered} in
            let style = Lui_paint.resolve_style store changelog state in
            expect "A faded link must retain the reference opacity and hover behavior"
              (style.rs_opacity = if hovered then 1. else 0.8);
            let ink = ref None in
            let scene = Lui_host.scene host in
            Lui_paint.paint
              {icon_hooks with
               layout=(fun id -> Lui_paint.placement_of_rect (rect id));
               state_of=(fun id -> if id=changelog then state else Lui_paint.state_neutral);
               text_ops=(fun id _ foreground _ -> if id=changelog then ink:=Some foreground; [])}
              store scene ~width:2880 ~height:1864 ~scale:2.
              ~clear:(Lui_scene.color 255 255 255 255);
            expect "A faded link must use the shared body text color even on hover"
              (!ink=Theme_vars.color_of "var(--ls-primary-text-color)")) [false;true];
          expect "General settings fill the article inside sixteen-point margins"
            (abs_float ((rect pane).w -. (rect (find_class "settings-article")).w +. 64.) < 1.);
          let nav =
            List.filter
              (fun id ->
                Lui_store.kind store id = "list-item"
                && has_class id "settings-menu-item")
              nodes
          in
          expect "Settings navigation maintains a two-point gap between rows"
            ((rect (List.nth nav 1)).y -. (rect (List.hd nav)).y = 68.);
          let modal_title = find_class "cp__settings-modal-title" in
          let text_engine =
            Text_engine.create
              ~scene:(fun () -> Lui_host.scene host)
              ~scale:(fun () -> 2.)
              ~store:(fun () -> store)
          in
          List.iter
            (fun item ->
              let rec descendants id =
                List.concat_map
                  (fun child ->
                    let child_id = Lui_store.node_id child in
                    child_id :: descendants child_id)
                  (Lui_store.children store id)
              in
              let children = descendants item in
              let image =
                List.find (fun id -> has_class id "ls-nav-item-icon") children
              in
              let label =
                if Lui_store.string_prop store item "text" <> None then item
                else List.find (fun id -> Lui_store.kind store id = "text") children
              in
              let value = Option.get (Lui_store.string_prop store label "text") in
              let _, text_x, _ =
                Text_engine.text_layout text_engine label (rect label) value
              in
              expect
                (Printf.sprintf
                   "Settings navigation icon inset %.2f, expected 21 device pixels"
                   ((rect image).x -. (rect item).x))
                (abs_float ((rect image).x -. (rect item).x -. 21.) < 0.01);
              expect "Settings navigation text must follow its icon badge by eight points"
                (abs_float (text_x -. (rect image).x -. (rect image).w -. 21.) < 0.01);
              expect "Settings navigation icon must stay vertically centered"
                (abs_float
                   ((rect image).y +. ((rect image).h /. 2.) -. (rect item).y
                  -. ((rect item).h /. 2.))
                <= 1.))
            nav;
          expect
            "Settings modal title does not use its measured twenty-four-point \
             line box"
            (abs_float
               (snd
                  (Text_engine.measure_text text_engine modal_title "Settings")
               -. 48.)
            < 0.001);
          let title = find_class "cp__settings-category-title" in
          let rendered_width =
            fst (Lui_text.measure (Text_engine.font_of store title) "General")
          in
          let title_font =
            Lui_text.create ~families:[ "Inter" ] ~size:16. ~weight:600 ()
          in
          expect
            "The category heading uses sixteen-point semibold type"
            (abs_float
               (rendered_width -. fst (Lui_text.measure title_font "General"))
            < 0.01);
          let checkbox =
            List.find (fun id -> Lui_store.kind store id = "checkbox") nodes
          in
          let article = rect (find_class "settings-article") in
          let scroll delta =
            ignore (A.handle surface (W.Input.Move ((article.x +. 120.) /. 2., (article.y +. 120.) /. 2.)));
            ignore (A.handle surface (W.Input.Wheel (0., delta)));
            ignore (A.repaint surface)
          in
          scroll (-500.);
          expect "Settings checkbox must include its caption in the hit target"
            ((rect checkbox).w > 32. && (rect checkbox).h = 56.
            && List.mem checkbox
                 (W.hit_path store (A.rects surface)
                    ~x:((rect checkbox).x +. (rect checkbox).w -. 4.)
                    ~y:((rect checkbox).y +. 28.)));
          scroll 500.;
          let cards = List.map (fun mode ->
            List.find (fun id ->
              Lui_store.string_prop store id "accessibility-identifier"
              = Some ("scheme-" ^ mode)) nodes) ["light";"dark";"system"] in
          List.iter (fun id ->
            let samples = List.filter (fun child ->
              Lui_store.kind store child = "row"
              && Lui_store.int_prop store child "height" = Some 63)
              (Lui_store.preorder ~root:id store) in
            expect "Each scheme contains a full-width or split snapshot preview"
              (List.fold_left (fun width child ->
                width + Option.get (Lui_store.int_prop store child "width")) 0 samples = 92))
            cards;
          let selected =
            List.find (fun id -> W.bool_prop store id "selected") cards
          in
          expect "Theme selection paints the entire card as an accent block"
            (not
               (List.exists
                  (function
                    | Lui_scene.Fill f ->
                        f.frect = rect selected && f.fcolor.a > 0
                    | _ -> false)
                  (Lui_host.scene host).ops));
          let trigger =
            List.find (fun id -> Lui_store.kind store id = "select") nodes
          in
          expect
            "Language select lacks an explicit background and 14-point \
             typography"
            (Lui_store.string_prop store trigger "background"
             = Some "hsl(var(--background))"
            && Lui_text.size (Text_engine.font_of store trigger) = 14.);
          let thumbnail_ring =
            List.find
              (fun id ->
                Lui_store.kind store id = "box"
                && Lui_store.int_prop store id "border-width" = Some 2)
              (Lui_store.preorder ~root:selected store)
          in
          List.iter
            (fun id ->
              let css =
                Option.get (Lui_store.string_prop store id "border-color")
              in
              expect
                "A Settings surface border resolves to transparent in the \
                 production theme"
                (match Theme_vars.color_of css with
                | Some color -> color.a > 0
                | None -> false))
            [ dialog; trigger; thumbnail_ring ];
          let fonts=List.map (fun name -> List.find (fun id ->
              Lui_store.string_prop store id "accessibility-identifier"=Some ("editor-font-" ^ name)) nodes)
            ["default";"serif";"mono"] in
          let font_text button ~caption = List.find (fun id ->
              Lui_store.kind store id="text"
              && (Lui_store.string_prop store id "text"=Some "Ag")<>caption)
            (Lui_store.preorder ~root:button store) in
          let font_sample = font_text (List.hd fonts) ~caption:false in
          let bold =
            Lui_text.create ~families:[ "Inter" ] ~size:14. ~weight:700 ()
          in
          expect "Font preview lost its bold sample"
            (abs_float
               (fst
                  (Lui_text.measure
                     (Text_engine.font_of store font_sample)
                     "Ag")
               -. fst (Lui_text.measure bold "Ag"))
            < 0.01);
          expect "Font choices have no eight-point gap"
            ((rect (List.nth fonts 1)).x
             -. ((rect (List.hd fonts)).x +. (rect (List.hd fonts)).w)
            = 16.);
          let global_label = List.find (fun id -> Lui_store.kind store id="checkbox"
            && Lui_store.string_prop store id "text"=Some (I18n.t "settings.general/editor-font-set-global")) nodes in
          expect "Global font checkbox label is not fourteen-point text"
            (Lui_text.size (Text_engine.font_of store global_label) = 14.);
          let font_name = font_text (List.hd fonts) ~caption:true in
          expect
            "Font preview captions differ from the measured eleven-point-two \
             text"
            (abs_float
               (Lui_text.size (Text_engine.font_of store font_name) -. 11.2)
            < 0.001);
          List.iter2
            (fun button families ->
              let sample = font_text button ~caption:false
              and caption = font_text button ~caption:true in
              List.iter
                (fun (id, size, weight) ->
                  let actual = Text_engine.font_of store id in
                  let expected = Lui_text.create ~families ~size ~weight () in
                  expect "Font preview uses the wrong resolved font family"
                    (Lui_text.family actual = Lui_text.family expected);
                  expect
                    "Font preview typography differs from its measured weight"
                    (abs_float
                       (fst (Lui_text.measure actual "Ag Default Serif Mono")
                       -. fst
                            (Lui_text.measure expected "Ag Default Serif Mono")
                       )
                    < 0.01))
                [ (sample, 14., 700); (caption, 11.2, 500) ])
            fonts
            [
              [ "Inter" ];
              [ "Lyon-Text"; "Georgia"; "ui-serif"; "serif" ];
              [ "iawriter-mono"; "Nitti"; "Menlo"; "Courier"; "monospace" ];
            ];
          List.iter prerr_endline (List.rev !errors);
          Option.iter
            (fun path ->
              let snapshot = Ui_theme.snapshot Ui_theme.Light in
              Theme_vars.install_snapshot
                (Yojson.Safe.to_string
                   (`Assoc
                      [
                        ("mode", `String "light");
                        ( "vars",
                          `Assoc
                            (List.map
                               (fun (key, value) -> (key, `String value))
                               snapshot.vars) );
                      ]));
              let scene =
                Lui_scene.create
                  ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:512 ~h:512)
                  ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:512 ~h:512)
              in
              let engine =
                Text_engine.create
                  ~scene:(fun () -> scene)
                  ~scale:(fun () -> 2.)
                  ~store:(fun () -> store)
              in
              let hooks =
                {
                  Lui_paint.default_hooks with
                  Lui_paint.color_of = Theme_vars.color_of;
                  layout = (fun id -> Lui_paint.placement_of_rect (rect id));
                  text_ops = Text_engine.text_ops engine;
                  image_of =
                    (fun id -> Host_icons.image_of ~hooks:icon_hooks store 2. id (rect id));
                  image_in =
                    (fun id region -> Host_icons.image_of ~hooks:icon_hooks store 2. id region);
                }
              in
              Lui_paint.paint hooks store scene ~width:2880 ~height:1864
                ~scale:2.
                ~clear:(Lui_scene.color 255 255 255 255);
              Out_channel.with_open_bin path (fun channel ->
                  Marshal.to_channel channel scene []);
              let border_at region =
                List.exists
                  (function
                    | Lui_scene.Fill fill ->
                        fill.frect = region
                        && fill.fborder <> (0., 0., 0., 0.)
                        && fill.fborder_color.a > 0
                    | _ -> false)
                  scene.ops
              in
              check "Native Settings dialog border resolves to transparent"
                (border_at (rect dialog));
              check "Native language select border resolves to transparent"
                (border_at (rect trigger));
              check
                "Native selected theme thumbnail has no visible selection ring"
                (List.exists
                   (function
                     | Lui_scene.Fill fill ->
                         fill.frect.w = 184. && fill.frect.h = 126.
                         && fill.fborder = (4., 4., 4., 4.)
                         && fill.fborder_color.a > 0
                     | _ -> false)
                   scene.ops))
            (Sys.getenv_opt "LOGSEQ_NATIVE_SETTINGS_SCENE");
          check "Native Settings visual geometry and typography" (!errors = []);
          Settings_state.set_tab "keymap";
          ignore (Lui_app.flush app);
          ignore (A.store_changed surface);
          ignore (A.repaint surface);
          let keymap_nodes = Lui_store.preorder ~root:(find_class "settings-article") store in
          let keymap_find name = List.find (fun id -> has_class id name) keymap_nodes in
          let keymap_header = keymap_find "cp__settings-header" in
          let key_button = keymap_find "shortcut-keystroke-inactive" in
          let search =
            List.find (fun id -> Lui_store.kind store id = "search-field") keymap_nodes
          in
          let pills = keymap_find "shortcut-filter-pills" in
          let category = keymap_find "th" in
          let command_rows =
            List.filter (fun id -> has_class id "shortcut-row") keymap_nodes
          in
          let command_label = keymap_find "ls-kbd-label" in
          (* embedded keymap pane: the settings-article scroll owns the
             viewport — its bound keeps the shortcut list inside the dialog *)
          let list_scroller =
            List.find
              (fun id ->
                Lui_store.kind store id = "scroll" && has_class id "settings-article")
              (Lui_store.preorder ~root:inner store)
          in
          expect "Keymap search button must use fourteen-point text"
            (Lui_text.size (Text_engine.font_of store key_button) = 14.);
          expect "Keymap search button must be thirty points high"
            ((rect key_button).h = 60.);
          expect (Printf.sprintf "Keymap toolbar gap from its own header %.2f" (((rect key_button).y -. ((rect keymap_header).y +. (rect keymap_header).h)) /. 2.))
            ((rect key_button).y -. ((rect keymap_header).y +. (rect keymap_header).h)
            = 40.);
          expect "Keymap search field must keep its twelve-point toolbar gap"
            (abs_float ((rect key_button).x -. ((rect search).x +. (rect search).w) -. 24.) < 0.01);
          expect (Printf.sprintf "Keymap category line box plus padding must occupy 30 points, got %.2f" ((rect category).h /. 2.))
            (abs_float ((rect category).h -. 60.) < 0.01);
          let category_text =
            List.find
              (fun id -> Lui_store.kind store id = "text")
              (Lui_store.preorder ~root:category store)
          in
          expect "Keymap category text must be fourteen points"
            (Lui_text.size (Text_engine.font_of store category_text) = 14.);
          let disclosure =
            List.find
              (fun id -> Lui_store.kind store id = "icon")
              (Lui_store.preorder ~root:category store)
          in
          expect "Keymap category disclosure has no visible fourteen-point target"
            ((rect disclosure).w = 28. && (rect disclosure).h = 28.);
          expect "Keymap command text must be fourteen points"
            (Lui_text.size (Text_engine.font_of store command_label) = 14.);
          expect (Printf.sprintf "Keymap commands must retain their declared line box, padding and margin, got %.2f points" (((rect (List.nth command_rows 1)).y -. (rect (List.hd command_rows)).y) /. 2.))
            (abs_float ((rect (List.nth command_rows 1)).y -. (rect (List.hd command_rows)).y -. 78.) < 0.01);
          expect "Keymap rows must leave a ten-point label inset"
            ((rect command_label).x -. (rect (List.hd command_rows)).x = 20.);
          expect "Keymap needs a bounded internal scroll viewport"
            ((rect list_scroller).h > 0.
            && (rect list_scroller).y +. (rect list_scroller).h
               <= (rect inner).y +. (rect inner).h
            && W.Ui.scroll_cap (A.ui surface) list_scroller > 0.);
          let keymap_scene =
            Lui_scene.create
              ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:512 ~h:512)
              ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:512 ~h:512)
          in
          let keymap_engine =
            Text_engine.create
              ~scene:(fun () -> keymap_scene)
              ~scale:(fun () -> 2.)
              ~store:(fun () -> store)
          in
          let keymap_hooks =
            {
              Lui_paint.default_hooks with
              Lui_paint.color_of = Theme_vars.color_of;
              layout = (fun id -> Lui_paint.placement_of_rect (rect id));
              text_ops = Text_engine.text_ops keymap_engine;
              image_of = (fun id -> Host_icons.image_of ~hooks:icon_hooks store 2. id (rect id));
              image_in = (fun id region -> Host_icons.image_of ~hooks:icon_hooks store 2. id region);
            }
          in
          Lui_paint.paint keymap_hooks store keymap_scene ~width:2880 ~height:1864
            ~scale:2.
            ~clear:(Lui_scene.color 255 255 255 255);
          let visible_face region =
            List.exists
              (function
                | Lui_scene.Fill fill ->
                    fill.frect = region
                    && (fill.fcolor.a > 0
                       || (fill.fborder <> (0., 0., 0., 0.) && fill.fborder_color.a > 0)
                       )
                | _ -> false)
              keymap_scene.ops
          in
          expect "Keymap independent filter pills must not acquire a shared track"
            (not (visible_face (rect pills)));
          expect "Shortcut rows share one group surface below each heading"
            (visible_face (rect (Option.get (Lui_store.parent store (List.hd command_rows)))));
          let key_icons =
            List.filter
              (function
                | Lui_scene.Image image ->
                    let region = image.irect2 and button = rect key_button in
                    region.x >= button.x && region.y >= button.y
                    && region.x +. region.w <= button.x +. button.w
                    && region.y +. region.h <= button.y +. button.h
                | _ -> false)
              keymap_scene.ops
          in
          expect "Search-by-keys paints a duplicate or missing keyboard icon"
            (List.length key_icons = 1);
          let search_region = rect search in
          let inside_search (region : Lui_scene.rect) =
            region.w > 0. && region.h > 0.
            && region.x >= search_region.x
            && region.y >= search_region.y
            && region.x +. region.w <= search_region.x +. search_region.w
            && region.y +. region.h <= search_region.y +. search_region.h
          in
          let search_icons =
            List.filter_map
              (function
                | Lui_scene.Image image when inside_search image.irect2 ->
                    Some image.irect2
                | _ -> None)
              keymap_scene.ops
          in
          expect "Keymap search needs exactly one visible leading icon"
            (List.length search_icons = 1);
          List.iter
            (fun icon ->
              let seen = ref false in
              let covered =
                List.exists
                  (function
                    | Lui_scene.Image image when image.irect2 = icon ->
                        seen := true;
                        false
                    | Lui_scene.Fill fill when !seen ->
                        fill.fcolor.a = 255 && fill.fopacity = 1.
                        && fill.frect.x <= icon.x && fill.frect.y <= icon.y
                        && fill.frect.x +. fill.frect.w >= icon.x +. icon.w
                        && fill.frect.y +. fill.frect.h >= icon.y +. icon.h
                    | _ -> false)
                  keymap_scene.ops
              in
              expect "The input surface must not cover its leading search icon"
                (not covered))
            search_icons;
          let search_layout, search_text_x, _ =
            Text_engine.text_layout keymap_engine search search_region "Undo"
          in
          expect "Keymap search text must include its border and icon slot"
            (search_text_x -. search_region.x = 58.);
          let first_caret = Lui_text.caret_rect search_layout 0 in
          expect "Keymap search caret must include its border and icon slot"
            (search_text_x +. first_caret.rx -. search_region.x = 58.);
          let placeholder = I18n.t "keymap/search-placeholder" in
          let focused_layout =
            Text_engine.input_layout keymap_engine search search_region placeholder
          in
          let caret = Text_engine.input_caret keymap_engine focused_layout 0 in
          expect "Focused Keymap search must leave room for the full text line"
            (caret.y >= focused_layout.inner.y
             && caret.y +. caret.h <= focused_layout.inner.y +. focused_layout.inner.h);
          expect "The search icon must not intercept its field's hit target"
            (List.mem search
               (W.hit_path store (A.rects surface) ~x:(search_region.x +. 24.)
                  ~y:(search_region.y +. (search_region.h /. 2.))));
          let previous_app = !Native_embed.current_app
          and previous_flush = !Runtime.app_flush
          and previous_provider = !Dom_ext.doc_elements_provider
          and previous_host_op = !Host.host_op in
          Fun.protect
            ~finally:(fun () ->
              Native_embed.current_app := previous_app;
              Runtime.app_flush := previous_flush;
              Dom_ext.doc_elements_provider := previous_provider;
              Host.host_op := previous_host_op)
            (fun () ->
              Native_embed.current_app := Some app;
              (Runtime.app_flush := fun () -> ignore (Lui_app.flush app));
              Dom_ext.doc_elements_provider := Native_embed.collect_elements;
              let focused_input = ref 0 in
              let env : Host_requests.env =
                {
                  store;
                  ui = A.ui surface;
                  rects = A.rects surface;
                  rect_of = rect;
                  scale = (fun () -> 2.);
                  measure =
                    (fun _ _ -> failwith "Unexpected keymap measurement request");
                  image_size_of = (fun _ -> None);
                  text_flow=(fun _ -> None);text_layout =
                    (fun _ _ -> failwith "Unexpected keymap text-layout request");
                  apply_batch = (fun _ -> failwith "Unexpected keymap batch request");
                  apply_actions = (fun _ -> failwith "Unexpected keymap action request");
                  set_ime_rect = (fun _ -> failwith "Unexpected keymap IME request");
                  focused_text_input = (fun id -> focused_input := id);
                  toggle_native_performance = (fun () -> failwith "Unexpected native performance toggle");
                  repaint = (fun () -> failwith "Unexpected keymap repaint request");
                }
              in
              (Host.host_op :=
                 fun name body ->
                   if name <> "dom-op" then
                     failwith ("Unexpected keymap host request: " ^ name);
                   let separator = String.index body '\n' in
                   Host_requests.dom_op env
                     (String.sub body 0 separator)
                     (String.sub body (separator + 1)
                        (String.length body - separator - 1)));
              let dispatch event =
                ignore (Lui_app.dispatch_event app event);
                ignore (Lui_app.flush app)
              in
              let count_class name =
                List.length
                  (List.filter (fun id -> has_class id name) (Lui_store.preorder store))
              in
              let categories =
                List.filter_map
                  (function Keymap_data.Category label -> Some label | _ -> None)
                  Keymap_data.items
              in
              expect "Native Keymap must retain its empty category headings"
                (count_class "th" = List.length categories);
              let all_rows = count_class "shortcut-row" in
              let undo_rows = Keymap_data.count ~query:"Undo" ~label:Settings_shortcuts.keymap_label Keymap_data.All in
              expect "Undo search must retain actual command matches" (undo_rows > 0);
              let category_toggle () =
                List.find
                  (fun id ->
                    Lui_store.string_prop store id "accessibility-label"
                    = Some (I18n.t "keymap/toggle-categories-pane"))
                  (Lui_store.preorder store)
              in
              let first_category () =
                List.find (fun id -> has_class id "th") (Lui_store.preorder store)
              in
              let category_tools () =
                List.filter
                  (fun id ->
                    let label = Lui_store.string_prop store id "accessibility-label" in
                    label = Some (I18n.t "keymap/toggle-categories-pane")
                    || label = Some (I18n.t "keymap/refresh-all"))
                  (Lui_store.preorder store)
              in
              expect "Native empty query must show category actions"
                (List.length (category_tools ()) = 2);
              dispatch (Press (first_category ()));
              expect "Native individual collapse must retain other groups"
                (count_class "shortcut-row" > 0 && count_class "shortcut-row" < all_rows);
              dispatch (Press (category_toggle ()));
              expect "Native global toggle must collapse a partly collapsed list"
                (count_class "shortcut-row" = 0);
              dispatch (TextChanged (search, "Undo"));
              expect "Native search must ignore collapsed category state"
                (count_class "shortcut-row" = undo_rows && count_class "th" = 0);
              expect "Native query results must hide category actions"
                (category_tools () = []);
              dispatch (TextChanged (search, ""));
              expect "Native clearing search must retain collapsed categories"
                (count_class "shortcut-row" = 0);
              expect "Native clearing search must restore category actions"
                (List.length (category_tools ()) = 2);
              dispatch (Press (first_category ()));
              expect "Native individual expansion must open just one group"
                (count_class "shortcut-row" > 0 && count_class "shortcut-row" < all_rows);
              dispatch (Press (category_toggle ()));
              expect "Native global toggle must collapse a partly expanded list"
                (count_class "shortcut-row" = 0);
              dispatch (Press (category_toggle ()));
              expect "Native global toggle must expand all collapsed groups"
                (count_class "shortcut-row" = all_rows);
              dispatch (TextChanged (search, "Undo"));
              expect "Native Keymap search does not retain categorized fuzzy matches"
                (count_class "shortcut-row" = undo_rows && count_class "th" = 0);
              let clear =
                List.find
                  (fun id ->
                    Lui_store.string_prop store id "accessibility-label"
                    = Some (I18n.t "keymap/clear-search"))
                  (Lui_store.preorder store)
              in
              W.Ui.set_focused (A.ui surface) store clear;
              dispatch (Press clear);
              expect "Native query clear must preserve the field and reset its text"
                (Lui_store.string_prop store search "text" = Some ""
                && List.mem search (Lui_store.preorder store));
              expect "Native query clear must restore host text-input focus"
                (W.Ui.focused (A.ui surface) = search && !focused_input = search);
              expect "Native query clear must restore category headings"
                (count_class "th" > 0);
              let row_ids () =
                List.filter (fun id -> has_class id "shortcut-row")
                  (Lui_store.preorder store)
              in
              let grouped_row_ids = row_ids () in
              let before_recording = Gc.allocated_bytes () in
              dispatch (Press key_button);
              let recording_bytes = Gc.allocated_bytes () -. before_recording in
              Printf.eprintf "native recorder open allocation: %.0f bytes\n" recording_bytes;
              expect "Opening native recording must allocate less than 2 MB"
                (recording_bytes < 2_000_000.);
              expect "Opening native recording must preserve command rows"
                (row_ids () = grouped_row_ids);
              expect "Native keystroke filter does not own keyboard recording"
                (Keyboard_capture.active () && count_class "shortcut-filter-popover" = 1);
              let key name primary =
                let target =
                  match
                    List.find_opt
                      (fun id -> has_class id "shortcut-filter-popover")
                      (Lui_store.preorder store)
                  with
                  | Some id ->
                      [
                        ("nodeId", Js.Json.JNumber (float_of_int id));
                        ("target", Native_embed.ext_snapshot (Lui_app.runtime app) id);
                      ]
                  | None -> []
                in
                Platform.emit_event "keydown"
                  (Js.Json.JObject
                     (target
                      @ [
                          ("key", Js.Json.JString name);
                          ("metaKey", Js.Json.JBoolean (primary && Ui_services.env_is_mac ()));
                          ("ctrlKey", Js.Json.JBoolean (primary && not (Ui_services.env_is_mac ())));
                        ]))
              in
              let before_empty_dismissal = Gc.allocated_bytes () in
              key "Escape" false;
              let empty_dismissal_bytes =
                Gc.allocated_bytes () -. before_empty_dismissal
              in
              Printf.eprintf "native empty recorder close allocation: %.0f bytes\n"
                empty_dismissal_bytes;
              expect "Closing empty native recording must allocate less than 4 MB"
                (empty_dismissal_bytes < 4_000_000.);
              expect "Closing empty native recording must preserve command rows"
                (row_ids () = grouped_row_ids);
              dispatch (Press key_button);
              ignore (A.store_changed surface);
              ignore (A.repaint surface);
              let recorder () = List.find (fun id -> has_class id "shortcut-filter-popover")
                  (Lui_store.preorder store) in
              if Lui_store.bool_prop store (recorder ()) "appear-enabled"
              then dispatch (Appear (recorder ()));
              expect "Native recorder appearance must focus its content"
                (W.Ui.focused (A.ui surface) = recorder ());
              let anchor_gap () = (rect (recorder ())).y -. ((rect key_button).y +. (rect key_button).h) in
              let initial_anchor_gap = anchor_gap () in
              key "k" true;
              ignore (A.store_changed surface);
              ignore (A.repaint surface);
              expect "Native key-filter clear must not replace the popover anchor"
                (abs_float (anchor_gap () -. initial_anchor_gap) < 0.01);
              expect "Native keystroke recording does not filter matching commands"
                (count_class "shortcut-row" = 1 && count_class "th" = 0);
              let active_trigger = List.find (fun id ->
                  has_class id "shortcut-keystroke-active") (Lui_store.preorder store) in
              let rec trigger_contains id =
                id = active_trigger || match Lui_store.parent store id with
                  | Some parent -> trigger_contains parent
                  | None -> false in
              let trigger_rect = rect active_trigger in
              List.iter (fun id ->
                  let child = rect id in
                  if child.w > 0. && child.h > 0. then
                  expect (Printf.sprintf
                    "Native shortcut trigger must contain %s #%d (x=%.2f w=%.2f, button x=%.2f w=%.2f)"
                    (Lui_store.kind store id) id child.x child.w trigger_rect.x trigger_rect.w)
                    (child.x >= trigger_rect.x
                     && child.x +. child.w <= trigger_rect.x +. trigger_rect.w))
                (List.filter trigger_contains (Lui_store.preorder store));
              key "c" true;
              expect
                "Native recorded prefixes must include multi-stroke command bindings"
                (count_class "shortcut-row" = 3);
              let timer_ids_before =
                Hashtbl.fold (fun id _ ids -> id :: ids) Host.timers []
              in
              key "Tab" false;
              expect "Native Tab is not captured as a shortcut stroke"
                (Option.is_some
                   (Ui_services.dom_query
                      ".shortcut-filter-popover [data-shortcut-binding=\"tab\"]"));
              key "Backspace" false;
              for _ = 1 to 5 do key "PageDown" false done;
              ignore (A.store_changed surface);
              ignore (A.repaint surface);
              let popup = recorder () in
              let rec in_popup id =
                id = popup || match Lui_store.parent store id with
                  | Some parent -> in_popup parent
                  | None -> false
              in
              let popup_nodes = List.filter in_popup (Lui_store.preorder store) in
              let recorded_keys = List.filter (fun id ->
                  match Lui_store.string_prop store id "data-attrs" with
                  | Some raw -> List.mem ("data-shortcut-binding", "pagedown")
                      (Lui_protocol.data_attrs_decode raw)
                  | None -> false) popup_nodes in
              let remove = List.find (fun id ->
                  Lui_store.string_prop store id "accessibility-label"
                    = Some (I18n.t "keymap/remove-filter")) popup_nodes in
              let shell = rect popup and action = rect remove in
              let contained (r : Lui_scene.rect) = r.x >= shell.x +. 31.9
                  && r.x +. r.w <= shell.x +. shell.w -. 31.9
                  && r.y >= shell.y && r.y +. r.h <= shell.y +. shell.h in
              expect "Native recorder must retain all five named strokes"
                (List.length recorded_keys = 5);
              List.iter (fun id ->
                  let region = rect id in
                  expect "Native recorded keys must stay inside the popup content"
                    (contained region);
                  expect "Native recorded keys must not overlap their remove action"
                    (region.x +. region.w <= action.x
                     || region.x >= action.x +. action.w
                     || region.y +. region.h <= action.y
                     || region.y >= action.y +. action.h)) recorded_keys;
              expect "Native recording must preserve its remove target"
                (contained action && action.w >= 32. && action.h >= 32.
                 && List.mem remove (W.hit_path store (A.rects surface)
                   ~x:(action.x +. action.w /. 2.)
                   ~y:(action.y +. action.h /. 2.)));
              W.Ui.set_focused (A.ui surface) store remove;
              dispatch (Press remove);
              expect "Native recording clear must restore popup focus"
                (W.Ui.focused (A.ui surface) = recorder ());
              key "Tab" false;
              let filtered_row_ids = row_ids () in
              let before_dismissal = Gc.allocated_bytes () in
              key "Escape" false;
              let dismissal_bytes = Gc.allocated_bytes () -. before_dismissal in
              Printf.eprintf "native recorder close allocation: %.0f bytes\n" dismissal_bytes;
              expect "Closing native recording must allocate less than 2 MB"
                (dismissal_bytes < 2_000_000.);
              expect "Closing native recording must preserve filtered command rows"
                (row_ids () = filtered_row_ids);
              expect "Closing native recording must cancel its pending timer"
                (Hashtbl.fold
                   (fun id _ ok -> ok && List.mem id timer_ids_before)
                   Host.timers true);
              expect "Native Escape must dismiss only the recorder and release capture"
                ((not (Keyboard_capture.active ()))
                && count_class "shortcut-filter-popover" = 0
                && List.mem search (Lui_store.preorder store));
              let clear_keys =
                List.find
                  (fun id ->
                    Lui_store.string_prop store id "accessibility-label"
                    = Some (I18n.t "keymap/clear-keystroke-filter"))
                  (Lui_store.preorder store)
              in
              dispatch (Press clear_keys);
              expect "Native key-filter clear must restore grouped commands"
                (count_class "th" > 0);
              let saved_shortcuts = Ui_services.storage_get "ls-shortcuts" in
              let refresh () =
                let target = List.find (fun id ->
                    Lui_store.string_prop store id "accessibility-label"
                    = Some (I18n.t "keymap/refresh-all")) (Lui_store.preorder store) in
                dispatch (Press target)
              in
              let displays value = List.exists (fun id ->
                  Lui_store.string_prop store id "text" = Some value)
                  (Lui_store.preorder store) in
              Ui_services.storage_set "ls-shortcuts"
                "{:ui/toggle-left-sidebar [\"f8\"]}";
              refresh ();
              expect "Native Refresh must load the persisted shortcut"
                (displays "F8");
              expect "Native Custom count must include the persisted shortcut"
                (Keymap_data.count Keymap_data.Custom = 1);
              let command = List.find (fun (c : Cmdk_services.cmd) ->
                  c.id = "ui/toggle-left-sidebar") ((Cmdk_host.services ()).commands ()) in
              expect "Native command palette must read the same shortcut"
                (command.sc = "f8");
              Ui_services.storage_set "ls-shortcuts"
                "{:ui/toggle-left-sidebar [\"f9\"]}";
              refresh ();
              expect "Native Refresh must replace stale shortcut keycaps"
                (displays "F9" && not (displays "F8"));
              (match saved_shortcuts with
               | Some value -> Ui_services.storage_set "ls-shortcuts" value
               | None -> Ui_services.storage_remove "ls-shortcuts");
              refresh ());
          List.iter prerr_endline (List.rev !errors);
          check "Native Keymap visual geometry and typography" (!errors = [])));
  print_endline "native settings visual geometry: OK"

let () =
  let failures = ref [] in
  let expect message condition =
    if not condition then failures := message :: !failures
  in
  List.iter
    (fun scale ->
      let store = Lui_store.create () in
      let scene =
        Lui_scene.create
          ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:128 ~h:128)
          ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:128 ~h:128)
      in
      let engine =
        Text_engine.create
          ~scene:(fun () -> scene)
          ~scale:(fun () -> scale)
          ~store:(fun () -> store)
      in
      List.iter (Lui_store.apply_op store)
        [
          CreateNode (820000, Column);
          CreateNode (820001, Paragraph);
          InsertChild (820000, 820001, 0);
          SetProp (820000, FontSize, StringValue "14px");
          SetProp (820001, FontSize, StringValue "20px");
        ];
      let text = "a\na" in
      let verify value pitch =
        Lui_store.apply_op store (SetProp (820000, LineHeight, value));
        let rect =
          Lui_scene.rect 0. 0. (200. *. scale) (2. *. pitch *. scale)
        in
        let layout, _, y = Text_engine.text_layout engine 820001 rect text in
        expect "Native text layout ignores the declared line pitch"
          (abs_float (layout.lay_height -. (2. *. pitch)) < 0.001);
        expect "Native measured height differs from its text layout"
          (abs_float
             (snd (Text_engine.measure_text engine 820001 text)
             -. (2. *. pitch *. scale))
          < 0.001);
        let caret = Lui_text.caret_rect layout 2 in
        expect "Native caret does not follow the styled line box"
          (abs_float (caret.ry -. pitch) < 0.001
          && abs_float (caret.rh -. pitch) < 0.001);
        expect "Native hit testing chooses a line from the natural font pitch"
          (Lui_text.hit_test layout (0., pitch *. 1.5) = 2);
        scene.glyphs <- [];
        ignore
          (Text_engine.text_ops engine 820001 rect
             (Lui_scene.color 0 0 0 255)
             text);
        (match scene.glyphs with
        | [ second; first ] ->
            expect "Native painted line pitch differs from layout and caret"
              (abs_float (second.gbox.gy -. first.gbox.gy -. (pitch *. scale)) <= 1.)
        | _ ->
            failures :=
              "Expected two native glyphs for line-height verification"
              :: !failures);
        expect
          "Native line boxes unexpectedly shift vertically inside their exact \
           height"
          (abs_float y < 0.001);
        let repeated, _, _ = Text_engine.text_layout engine 820001 rect text in
        expect "Repeated line-height layout does not reuse the bounded cache"
          (repeated == layout)
      in
      List.iter
        (fun (value, pitch) -> verify value pitch)
        [
          (StringValue "1.5", 30.);
          (StringValue "28px", 28.);
          (StringValue "1.75rem", 28.);
          (StringValue "2em", 28.);
          (StringValue "150%", 21.);
          (FloatValue 24., 24.);
          (StringValue "10px", 10.);
          (StringValue "40px", 40.);
        ];
      Lui_store.apply_op store
        (SetProp (820001, LineHeight, StringValue "16px"));
      let layout, _, _ =
        Text_engine.text_layout engine 820001
          (Lui_scene.rect 0. 0. 400. 64.)
          text
      in
      expect "A child's explicit line height does not override its ancestor"
        (abs_float (layout.lay_height -. 32.) < 0.001);
      Lui_store.apply_op store
        (SetProp (820001, LineHeight, StringValue "normal"));
      let layout, _, _ =
        Text_engine.text_layout engine 820001
          (Lui_scene.rect 0. 0. 400. 200.)
          text
      in
      let natural = Lui_text.layout (Text_engine.font_of store 820001) text in
      expect "Normal line height no longer uses font metrics"
        (layout.lay_height = natural.lay_height))
    [ 1.; 2. ];
  List.iter prerr_endline (List.rev !failures);
  check "Native styled line height across measure, paint, caret and hit testing"
    (!failures = []);
  print_endline "native styled line height: OK"

let () =
  let scale = 1.25 in
  let store = Lui_store.create () in
  let id = 820002 in
  Lui_store.apply_op store (CreateNode (id, Paragraph));
  let scene =
    Lui_scene.create
      ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:128 ~h:128)
      ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:128 ~h:128)
  in
  let engine =
    Text_engine.create ~scene:(fun () -> scene) ~scale:(fun () -> scale)
      ~store:(fun () -> store)
  in
  let rect = Lui_scene.rect 0. 0. 240. 32. in
  let text = "a" in
  let layout, _, origin_y = Text_engine.text_layout engine id rect text in
  let baseline = origin_y +. layout.lay_lines.(0).ll_baseline *. scale in
  let aligned_y = Float.ceil baseline -. baseline in
  let glyph_y y =
    scene.glyphs <- [];
    ignore (Text_engine.text_ops engine id { rect with y } (Lui_scene.color 0 0 0 255) text);
    match scene.glyphs with
    | [glyph] -> glyph.gbox.gy
    | _ -> failwith "Expected one glyph for baseline verification"
  in
  check "A quarter-pixel baseline offset must preserve the glyph's device row"
    (glyph_y aligned_y = glyph_y (aligned_y +. 0.25))

let () =
  List.iter (fun scale ->
    let store = Lui_store.create () in
    let scene = Lui_scene.create
      ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:128 ~h:128)
      ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:128 ~h:128) in
    let engine = Text_engine.create ~scene:(fun () -> scene)
      ~scale:(fun () -> scale) ~store:(fun () -> store) in
    let caption = "Expand block references automatically when zoom-in" in
    List.iter (Lui_store.apply_op store)
      [CreateNode (830001,Label);CreateNode (830002,Button);
       SetProp (830001,FontSize,StringValue "14px");
       SetProp (830001,LineHeight,StringValue "20px");
       SetProp (830002,FontSize,StringValue "14px")];
    let rect = Lui_scene.rect 0. 0. (160.*.scale) (100.*.scale) in
    let label,_,_ = Text_engine.text_layout engine 830001 rect caption in
    check "Settings labels must wrap at their offered grid-column width"
      (abs_float (label.lay_wrap-.(160.*.scale+.1.)/.scale)<0.01
       && label.lay_height>20. && Array.length label.lay_lines>1);
    let _,measured_height = Text_engine.measure_text ~width:(161.*.scale) engine 830001 caption in
    check "Settings label paint and measured line heights must agree"
      (abs_float (measured_height-.label.lay_height*.scale)<0.01);
    let button,_,_ = Text_engine.text_layout engine 830002 rect caption in
    check "Ordinary control captions retain single-line layout"
      (button.lay_width>160.)) [1.;2.];
  print_endline "native settings label wrapping: OK"

let () =
  let first = Filename.temp_file "native-image-" ".png"
  and second = Filename.temp_file "native-image-" ".png" in
  let pressure =
    List.init 5 (fun _ -> Filename.temp_file "native-image-pressure-" ".png")
  in
  let tiny =
    List.init 33 (fun _ -> Filename.temp_file "native-image-tiny-" ".png")
  in
  let oversized = Filename.temp_file "native-image-oversized-" ".png" in
  Fun.protect
    ~finally:(fun () ->
      List.iter Sys.remove ((first :: second :: oversized :: pressure) @ tiny))
    (fun () ->
      let source = Image.create_rgb ~alpha:true 2 2 in
      Image.write_rgba source 0 0 255 0 0 255;
      Image.write_rgba source 1 0 0 255 0 128;
      Image.write_rgba source 0 1 0 0 255 255;
      Image.write_rgba source 1 1 255 255 255 0;
      let buffer = Buffer.create 128 in
      ImageLib.PNG.write (ImageUtil.chunk_writer_of_buffer buffer) source;
      List.iter
        (fun path ->
          Out_channel.with_open_bin path (fun channel ->
              output_string channel (Buffer.contents buffer)))
        [ first; second ];
      List.iter
        (fun path ->
          Out_channel.with_open_bin path (fun channel ->
              output_string channel (Buffer.contents buffer)))
        tiny;
      let write_image width height paths =
        let bitmap = Image.create_rgb ~alpha:true width height in
        let encoded = Buffer.create 1024 in
        ImageLib.PNG.write (ImageUtil.chunk_writer_of_buffer encoded) bitmap;
        List.iter
          (fun path ->
            Out_channel.with_open_bin path (fun channel ->
                output_string channel (Buffer.contents encoded)))
          paths
      in
      write_image 256 256 pressure;
      write_image 513 512 [ oversized ];
      if Host_platform.is_macos then begin
        let encoded = In_channel.with_open_bin oversized In_channel.input_all |> Bytes.of_string in
        let before = Gc.allocated_bytes () in
        let decoded = Host_image.decode encoded in
        let allocated = Gc.allocated_bytes () -. before in
        check "macOS PNG decoding allocates a buffer per pixel"
          (allocated < 2. *. 513. *. 512. *. 4.);
        check "macOS PNG decoding changed the bitmap dimensions"
          (match decoded with Ok image -> image.iw = 513 && image.ih = 512 | Error _ -> false)
      end;
      let store = Lui_store.create () in
      List.iter (Lui_store.apply_op store)
        [
          CreateNode (830000, FileImage);
          SetProp (830000, PathValue, StringValue first);
        ];
      let load () =
        Host_icons.image_of ~hooks:icon_hooks store 2. 830000 (Lui_scene.rect 0. 0. 100. 100.)
      in
      let original = Weak.create 1 and changed = Weak.create 1 in
      let verify () =
        let decoded = load () in
        check "Native file-image never decodes its PNG source"
          (Option.is_some decoded);
        let image = Option.get decoded in
        check "Native PNG decoding changed the source dimensions"
          (image.iw = 2 && image.ih = 2);
        check "Native PNG pixels lost orientation or premultiplied alpha"
          (List.init 16 (fun i -> Bytes.get_uint8 image.ipix i)
          = [ 255; 0; 0; 255; 0; 128; 0; 128; 0; 0; 255; 255; 0; 0; 0; 0 ]);
        check "Repeated native PNG paint decodes another image"
          (Option.get (load ()) == image);
        Weak.set original 0 (Some image);
        Lui_store.apply_op store
          (SetProp (830000, PathValue, StringValue second));
        let next = Option.get (load ()) in
        check "Changing a native image path reused the previous resource"
          (next.iid <> image.iid);
        Weak.set changed 0 (Some next)
      in
      verify ();
      Lui_store.apply_op store (DropNode 830000);
      Lui_store.apply_op store (CreateNode (830001, Icon));
      ignore
        (Host_icons.image_of ~hooks:icon_hooks store 1. 830001 (Lui_scene.rect 0. 0. 16. 16.));
      Gc.full_major ();
      let remount path =
        List.iter (Lui_store.apply_op store)
          [
            CreateNode (830002, FileImage);
            SetProp (830002, PathValue, StringValue path);
          ];
        let image =
          Option.get
            (Host_icons.image_of ~hooks:icon_hooks store 1. 830002
               (Lui_scene.rect 0. 0. 100. 100.))
        in
        let weak = Weak.create 1 in
        Weak.set weak 0 (Some image);
        Lui_store.apply_op store (DropNode 830002);
        ignore
          (Host_icons.image_of ~hooks:icon_hooks store 1. 830001 (Lui_scene.rect 0. 0. 16. 16.));
        weak
      in
      let remounted = remount first in
      check "Remounting a native PNG decodes the same resource again"
        (match (Weak.get original 0, Weak.get remounted 0) with
        | Some original_image, Some next -> original_image == next
        | _ -> false);
      List.iter (fun path -> ignore (remount path)) pressure;
      Gc.full_major ();
      check "Native PNG resource cache exceeds its pixel budget"
        ((not (Weak.check original 0)) && not (Weak.check changed 0));
      let large = remount oversized in
      Gc.full_major ();
      check "Oversized unmounted PNG remains in the resource cache"
        (not (Weak.check large 0));
      let oldest = remount (List.hd tiny) in
      List.iter (fun path -> ignore (remount path)) (List.tl tiny);
      Gc.full_major ();
      check "Native PNG resource cache retains an unbounded path history"
        (not (Weak.check oldest 0));
      let previous = remount first in
      Image.write_rgba source 0 0 64 0 0 255;
      Buffer.clear buffer;
      ImageLib.PNG.write (ImageUtil.chunk_writer_of_buffer buffer) source;
      Out_channel.with_open_bin first (fun channel ->
          output_string channel (Buffer.contents buffer));
      let updated = remount first in
      check "Remounting a modified PNG reuses stale pixels"
        (match (Weak.get previous 0, Weak.get updated 0) with
        | Some previous_image, Some updated_image ->
            previous_image.iid <> updated_image.iid
            && Bytes.get_uint8 updated_image.ipix 0 = 64
        | _ -> false));
  print_endline "native PNG decoding and bounded resource reuse: OK"

let () =
  Option.iter
    (fun _ ->
      let store = Lui_store.create () in
      List.iteri
        (fun index mode ->
          let id = 840000 + index and path = "img/" ^ mode ^ "-theme.png" in
          List.iter (Lui_store.apply_op store)
            [
              CreateNode (id, FileImage);
              SetProp (id, PathValue, StringValue path);
            ];
          let before = Unix.gettimeofday () in
          let image =
            Option.get
              (Host_icons.image_of ~hooks:icon_hooks store 2. id (Lui_scene.rect 0. 0. 184. 126.))
          in
          check "Bundled native theme PNG has unexpected dimensions"
            (image.iw = 160 && image.ih = 92);
          Printf.printf "native theme PNG %s decoded %d bytes in %.3f ms\n%!"
            mode (Bytes.length image.ipix)
            ((Unix.gettimeofday () -. before) *. 1000.))
        [ "light"; "dark"; "system" ];
      let before = Unix.gettimeofday () in
      for cycle = 0 to 19 do
        List.iteri
          (fun index mode ->
            let id = 841000 + (cycle * 3) + index in
            List.iter (Lui_store.apply_op store)
              [
                CreateNode (id, FileImage);
                SetProp
                  (id, PathValue, StringValue ("img/" ^ mode ^ "-theme.png"));
              ];
            ignore
              (Host_icons.image_of ~hooks:icon_hooks store 2. id (Lui_scene.rect 0. 0. 184. 126.));
            Lui_store.apply_op store (DropNode id))
          [ "light"; "dark"; "system" ]
      done;
      Printf.printf "native theme PNG remount mean %.3f ms/three images\n%!"
        ((Unix.gettimeofday () -. before) *. 1000. /. 20.);
      print_endline "native bundled theme PNGs: OK")
    (Sys.getenv_opt "LOGSEQ_NATIVE_ASSET_DIR")

let () =
  List.iter (fun scale ->
      let store = Lui_store.create () in
      List.iter (Lui_store.apply_op store)
        [CreateNode (850000, Column); CreateNode (850001, MenuItem);
         SetProp (850001, TextValue, StringValue "English");
         SetProp (850001, FontSize, StringValue "14px");
         SetProp (850001, LineHeight, StringValue "20px");
         SetProp (850001, PaddingHorizontal, IntValue 8);
         SetProp (850001, PaddingVertical, IntValue 6);
         InsertChild (850000, 850001, 0)];
      let scene = Lui_scene.create
        ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:64 ~h:64)
        ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:64 ~h:64) in
      let engine = Text_engine.create ~scene:(fun () -> scene)
        ~scale:(fun () -> scale) ~store:(fun () -> store) in
      let layout = Lui_layout.create () in
      Lui_layout.sync ~scale ~width:800. ~height:600. layout store
        ~measure:(fun id text width _ ->
          Some (Text_engine.pad_size store id ~scale
            (Text_engine.measure_text ~width:(Host_interaction.measure_width width) engine id text)));
      let row = Option.get (Lui_layout.rect layout 850001) in
      Printf.printf "native menu row scale=%.0f height=%.1f expected=%.1f\n%!"
        scale row.Lui_scene.h (32. *. scale);
      check "Menu row counts typed vertical padding twice"
        (abs_float (row.Lui_scene.h -. 32. *. scale) < 0.01))
    [1.; 2.];
  print_endline "native menu intrinsic padding: OK"


let () = with_test_entry (fun () ->
  let module W = Lui_window in
  let failures = ref [] in
  let expect message condition = if not condition then failures := message :: !failures in
  List.iter (fun recent ->
    let store = Lui_store.create () in
    let backend = {backend_profile=profile MacOS GenericHost;
      apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
    let page = Option.get (Decode.page_of_summary
      (Wire.Map [Wire.Keyword "block/uuid",Wire.Uuid "menu-page";
                 Wire.Keyword "block/title",Wire.String "Long page title that fills the entire available sidebar row"])) in
    let app = Lui_app.create backend () (fun () () -> ())
      (fun context _ _ ->
        let state value = Signal.state context.Lui_ui.ui_scheduler value in
        let st : Sidebar_state.t =
          {favorites=state [];home_page=state None;favorite_drop=state None; recents=state []; nav_checked=state [];
           nav_tag_uuids=state []; items=state []; block_sources=Hashtbl.create 8;
           open_menu=state ""; groups_collapsed=state [];
           left_width=state 246.; right_fraction=state 0.3; viewport_w=state 240.;
           restored_repo=ref None;restoring=ref true;history_repo=ref None;history_state=ref None} in
        (* Leave room for a real outside-click target below the anchored menu. *)
        Lui_elements.column ~width:240 ~height:640
          [Left_sidebar_view.page_item_el st page
             ~li_class:(if recent then "recent-item" else "favorite-item")
             ~recent ~key:"menu-page-row"]) in
    ignore (Lui_app.start app); ignore (Lui_app.flush app);
    let layout = Lui_layout.create () in
    let rects = W.Rects.create () in
    let ui = W.Ui.create () in
    W.Ui.set_scale ui 1.;
    let refresh_rects () =
      Lui_layout.sync ~scale:1. ~hidden:(W.Ui.hidden ui store)
        ~width:240. ~height:640. layout store;
      Hashtbl.reset rects;
      List.iter (fun id -> Option.iter (Hashtbl.replace rects id)
        (Lui_layout.rect layout id)) (Lui_store.preorder store);
      (* Model the native MenuTrigger hit cell supplied by its sizing box. *)
      List.iter (fun id ->
        if Lui_store.kind store id = "menu-trigger" then
          match Lui_store.parent store id with
          | Some cell
            when Lui_store.kind store cell = "box"
              && Lui_store.child_ids store cell = [id] ->
            Option.iter (Hashtbl.replace rects id) (Lui_layout.rect layout cell)
          | _ -> ()) (Lui_store.preorder store) in
    refresh_rects ();
    let has_class id name =
      match Lui_store.string_prop store id "style-class" with
      | Some value -> List.mem name (String.split_on_char ' ' value)
      | None -> false in
    let find name = List.find (fun id -> has_class id name) (Lui_store.preorder store) in
    let entry = Option.get (Lui_store.parent store (find "link-item")) in
    let more_button = List.find (fun id ->
      Lui_store.string_prop store id "accessibility-identifier" =
        Some "sidebar-page-actions-menu-page") (Lui_store.preorder store) in
    let click_at x y mods =
      let moved = W.Ui.handle ui store rects (W.Input.Move (x,y)) in
      let down = W.Ui.handle ui store rects (W.Input.Button_down (x,y,W.Input.Left,1,mods)) in
      let up = W.Ui.handle ui store rects (W.Input.Button_up (x,y,W.Input.Left,mods)) in
      moved @ down @ up in
    let click id mods =
      let r = W.Rects.get rects id in
      click_at (r.Lui_scene.x +. r.w /. 2.) (r.y +. r.h /. 2.) mods in
    let details acts = List.filter_map (function
      | W.Dispatch (PressDetail (id,d)) -> Some (id,d)
      | _ -> None) acts in
    let deliver acts = List.iter (function
      | W.Dispatch event -> ignore (Lui_app.dispatch_event app event)
      | _ -> ()) acts;
      ignore (Lui_app.flush app);
      refresh_rects () in
    let popup_menu () =
      List.find_opt (fun id ->
        Lui_store.kind store id = "dropdown-menu"
        && Lui_store.parent store id = Some more_button) (Lui_store.preorder store) in
    let popup_visible () =
      let ids = Lui_store.preorder store in
      match popup_menu () with
      | None -> false
      | Some menu ->
        W.Ui.open_menu ui = menu
        && List.exists (fun id ->
          Lui_store.kind store id = "menu-item"
          && Lui_store.string_prop store id "text" = Some (I18n.t "sidebar.right/open")) ids in
    let reaches_page_navigation acts = List.exists (function
      | W.Dispatch (Press id) when id = entry -> true
      | W.Dispatch (PressDetail (id, _)) when id = entry -> true
      | W.Dispatch (PointerUp (id, _)) when id = entry -> true
      | _ -> false) acts in
    let title = find "page-title" in
    let mask = find "sidebar-page-actions-mask" in
    let mask_opacity () = Lui_store.float_prop store mask "opacity" in
    let title_rect = W.Rects.get rects title in
    let title_width () =
      (W.Rects.get rects title).w -. float (Option.value ~default:0
        (Lui_store.int_prop store title "padding-right")) in
    let row_rect = W.Rects.get rects (find "link-item") in
    expect "The sidebar title should reach the row's trailing inset"
      (title_rect.x +. title_width () = row_rect.x +. row_rect.w -. 8.);
    let opacity () = Lui_store.float_prop store more_button "icon-opacity" in
    expect "Sidebar menu and fade should be hidden before pointer hover"
      (opacity () = Some 0. && mask_opacity () = Some 0.);
    deliver (W.Ui.handle ui store rects (W.Input.Move (48., 16.)));
    expect "Showing the menu should not relayout or shorten the title"
      (W.Rects.get rects title = title_rect && title_width () = title_rect.w);
    let fade = W.Rects.get rects mask and button = W.Rects.get rects more_button in
    expect "Hovering should reveal the menu over a fade that covers the hit box"
      (opacity () = Some 0.4 && mask_opacity () = Some 1. &&
       fade.x < button.x && fade.x +. fade.w = button.x +. button.w);
    expect "The faded end of the title should still navigate"
      (reaches_page_navigation (click_at (button.x -. 5.) 16. W.Input.mods_none));
    deliver (W.Ui.handle ui store rects (W.Input.Move (12., 500.)));
    expect "Leaving the row should restore its full title"
      (opacity () = Some 0. && mask_opacity () = Some 0. && W.Rects.get rects title = title_rect);
    List.iter (fun mods ->
      let acts = click more_button mods in
      expect "Sidebar more-button click must not reach a page navigation handler"
        (not (reaches_page_navigation acts));
      deliver acts;
      expect "Sidebar more-button click must open its owned popup" (popup_visible ());
      let second_acts = click more_button mods in
      expect "Sidebar more-button second click must not reach page navigation"
        (not (reaches_page_navigation second_acts));
      deliver second_acts;
      expect "Sidebar more-button second click must close its popup"
        (not (popup_visible ()));
      let reopen_acts = click more_button mods in
      deliver reopen_acts;
      expect "Sidebar more-button must reopen its popup" (popup_visible ());
      deliver (click_at 12. 500. W.Input.mods_none);
      expect "Sidebar outside click must close its popup" (not (popup_visible ()));
      let reopen_acts = click more_button mods in
      deliver reopen_acts;
      expect "Sidebar more-button must reopen after outside dismissal" (popup_visible ());
      deliver (W.Ui.handle ui store rects
        (W.Input.Key_down (W.Input.Escape, W.Input.mods_none, false)));
      expect "Sidebar Escape must close its popup" (not (popup_visible ())))
      [W.Input.mods_none; {W.Input.mods_none with shift=true}];
    W.Ui.set_focused ~kbd:true ui store more_button;
    deliver (W.Ui.handle ui store rects
      (W.Input.Key_down (W.Input.Return, W.Input.mods_none, false)));
    expect "Sidebar dots keyboard activation must open its popup" (popup_visible ());
    deliver (W.Ui.handle ui store rects
      (W.Input.Key_down (W.Input.Escape, W.Input.mods_none, false)));
    expect "Sidebar dots keyboard Escape must close its popup" (not (popup_visible ()));
    List.iter (fun target ->
      let ds = details (click target {W.Input.mods_none with shift=true}) in
      expect "Sidebar title and file icon must retain their Shift page-navigation target"
        (List.exists (fun (id,d) -> id=entry && d.modifiers land 2 <> 0) ds))
      [find "page-title"; find "page-icon"];
    ignore (Lui_app.dispose app)) [false;true];
  List.iter prerr_endline (List.rev !failures);
  check "Native sidebar page and menu input ownership" (!failures = []);
  print_endline "native sidebar page and menu input ownership: OK")

let () = with_test_entry (fun () ->
  let failures = ref [] in
  let expect message condition = if not condition then failures:=message::!failures in
  let old_sidebar = !Sidebar_state.st_ref and old_sidebar_model = !Sidebar_state.model_signal
  and old_model = !Runtime.read_model and old_worker = !Runtime.worker
  and old_send = !Runtime.app_send and old_flush = !Runtime.app_flush in
  let summary uuid = Wire.Map [Wire.Keyword "block/uuid",Wire.Uuid uuid;
                              Wire.Keyword "block/title",Wire.String "Same title"] in
  let target = Option.get (Decode.page_of_summary (summary "menu-target"))
  and current = Option.get (Decode.page_of_summary (summary "current-route")) in
  let store = Lui_store.create () and sidebar = ref None in
  let backend = {backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch;true)} in
  Runtime.worker := Some {Worker_client.invoke_fn=(fun name _ ->
      if name = "thread-api/pull" then Js.Promise.resolve Wire.Nil
      else failwith ("Unexpected page-menu mount request: " ^ name));
    on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
  let app = Lui_app.create backend
    {Model.initial with repo=Some "menu-fixture";route_page=Some current}
    (fun model (_ : Action.t) -> model) (fun ctx ms _ ->
      let state value = Signal.state ctx.Lui_ui.ui_scheduler value in
      let st : Sidebar_state.t =
        {favorites=state [target];home_page=state None;favorite_drop=state None;recents=state [];nav_checked=state [];
         nav_tag_uuids=state [];items=state [];block_sources=Hashtbl.create 8;
         open_menu=state "";groups_collapsed=state [];
         left_width=state 246.;right_fraction=state 0.3;viewport_w=state 1440.;
         restored_repo=ref None;restoring=ref true;history_repo=ref None;history_state=ref None} in
      sidebar:=Some st;Sidebar_state.st_ref:=Some st;Sidebar_state.model_signal:=Some ms;
      Lui_elements.column (Page_menu.page_items target @ [Left_sidebar_view.nav_edit_menu st])) in
  Fun.protect ~finally:(fun () ->
    ignore (Lui_app.dispose app);
    Sidebar_state.st_ref:=old_sidebar;Sidebar_state.model_signal:=old_sidebar_model;
    Runtime.read_model:=old_model;Runtime.worker:=old_worker;
    Runtime.app_send:=old_send;Runtime.app_flush:=old_flush) (fun () ->
      ignore (Lui_app.start app);ignore (Lui_app.flush app);
      let st = Option.get !sidebar in
      let item = List.find (fun id -> Lui_store.kind store id="menu-item")
        (Lui_store.preorder store) in
      let label () = Lui_store.string_prop store item "text" in
      expect "Native favorite label uses the route instead of its target"
        (label ()=Some (I18n.t "page/unfavorite"));
      expect "Native navigation checkbox menu displays a translation key instead of Pages"
        (List.exists (fun id ->
          Lui_store.string_prop store id "text"=Some (I18n.t "nav.all-pages/label"))
          (Lui_store.preorder store));
      Runtime.signal_set st.favorites [current];ignore (Lui_app.flush app);
      expect "Native favorite label does not follow its target UUID"
        (label ()=Some (I18n.t "page/add-to-favorites"));
      Runtime.signal_set st.favorites [target];ignore (Lui_app.flush app);
      expect "Native favorite label does not update on the existing row"
        (label ()=Some (I18n.t "page/unfavorite"));
      let favorites = Hashtbl.create 2 and writes = ref [] in
      Hashtbl.add favorites "menu-target" true;Hashtbl.add favorites "current-route" false;
      Runtime.worker:=Some {Worker_client.invoke_fn=(fun name args ->
          Js.Promise.resolve (match name,args with
            | "thread-api/favorited-page?",[_;Wire.Uuid uuid] ->
                Wire.Bool (Hashtbl.find favorites uuid)
            | "thread-api/set-page-favorite",[_;Wire.Uuid uuid;Wire.Bool value] ->
                writes:=(uuid,value)::!writes;Hashtbl.replace favorites uuid value;Wire.Nil
            | "thread-api/get-favorite-pages",[_] ->
                Wire.List (List.filter_map (fun uuid ->
                  if Hashtbl.find favorites uuid then Some (summary uuid) else None)
                  ["menu-target";"current-route"])
            | _ -> failwith ("Unexpected favorite fixture request: "^name)));
        on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
      Runtime.read_model:=(fun () -> Lui_app.model app);
      Runtime.app_send:=(fun _ -> false);Runtime.app_flush:=(fun () -> ());
      ignore (Lui_app.dispatch_event app (Press item));ignore (Lui_app.flush app);
      expect "Native favorite action mutates the current route instead of its target"
        (!writes=["menu-target",false]);
      expect "Native favorite action does not refresh the target's label"
        (label ()=Some (I18n.t "page/add-to-favorites")));
  List.iter prerr_endline (List.rev !failures);
  check "Native page-menu favorite target and reactive label" (!failures=[]);
  print_endline "native page-menu favorite target and reactive label: OK")

let () = with_test_entry (fun () ->
  let store = Lui_store.create () in
  let backend = { backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true) } in
  let property = Wire.Map
    [ Wire.Keyword "property-id", Wire.Keyword "user.property/MenuPosition"
    ; Wire.Keyword "property", Wire.Map
        [ Wire.Keyword "block/title", Wire.String "Menu position"
        ; Wire.Keyword "logseq.property/type", Wire.Keyword "number"
        ; Wire.Keyword "logseq.property/built-in?", Wire.Bool true ]
    ; Wire.Keyword "value", Wire.Int 42 ] in
  let app = Lui_app.create backend () (fun () () -> ()) (fun _ _ _ ->
    Properties_menu.menu_view ~owner_uuid:"menu-position-owner" ~owner_id:None
      ~owner_is_tag:false ~owner_title:"Menu fixture" ~refresh:(fun () -> ())
      ~close:(fun () -> ()) property) in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
    ignore (Lui_app.start app); ignore (Lui_app.flush app);
    let find f = List.find f (Lui_store.preorder store) in
    let trigger = find (fun id -> Lui_store.string_prop store id "accessibility-label" =
      Some (I18n.t "property/ui-position")) in
    ignore (Lui_app.dispatch_event app (Press trigger)); ignore (Lui_app.flush app);
    let submenu = find (fun id -> Lui_store.kind store id = "popover" &&
      Lui_query.popover_anchor store id = Some trigger) in
    let spec = Option.get (Host_interaction.native_menu_spec store submenu ~x:0. ~y:0.) in
    let open Yojson.Safe.Util in
    let labels = spec |> member "items" |> to_list |> List.map (fun item ->
      check "A property position is selectable through AppKit" (item |> member "enabled" |> to_bool);
      item |> member "label" |> to_string) in
    check "The AppKit property submenu exposes all positions"
      (labels = List.map (fun (_, label) -> I18n.t label) Properties_menu.positions));
  print_endline "native property position menu: OK")

let () = with_test_entry (fun () ->
  let failures = ref [] in
  let expect message condition = if not condition then failures:=message::!failures in
  let old_sidebar = !Sidebar_state.st_ref and old_sidebar_model = !Sidebar_state.model_signal in
  Sidebar_state.st_ref:=None;Sidebar_state.model_signal:=None;
  let snapshot = Ui_theme.snapshot Ui_theme.Light in
  Theme_vars.install_snapshot (Yojson.Safe.to_string (`Assoc
    ["mode",`String "light";"vars",`Assoc
      (List.map (fun (k,v) -> k,`String v) snapshot.vars)]));
  Theme_vars.set_dark false;
  Fun.protect ~finally:(fun () ->
    Sidebar_state.st_ref:=old_sidebar;
    Sidebar_state.model_signal:=old_sidebar_model) (fun () ->
    List.iter (fun scale ->
      let host_cell = ref None and labels = ref [] in
      let host () = Option.get !host_cell in
      let engine = lazy (Text_engine.create ~scene:(fun () -> Lui_host.scene (host ()))
        ~scale:(fun () -> scale) ~store:(fun () -> Lui_host.store (host ()))) in
      let hooks = {Lui_paint.default_hooks with color_of=Theme_vars.color_of;
        shadow_of=Lui_paint.parse_shadows Theme_vars.color_of;
        text_ops=(fun id r color text ->
          let scene = Lui_host.scene (host ()) in
          let previous = scene.Lui_scene.glyphs in
          let ops = Text_engine.text_ops (Lazy.force engine) id r color text in
          let rec bounds glyphs left top right =
            if glyphs==previous then left,top,right
            else match glyphs with
              | g::rest ->
                (* LCD-filtered subpixel bitmaps carry one more device
                   pixel of fringe than grayscale masks; logical text
                   placement does not include that extra fringe. *)
                let fringe = if g.Lui_scene.gsubpixel then 1. else 0. in
                bounds rest (min left (g.Lui_scene.gbox.gx+.fringe)) (min top (g.gbox.gy+.fringe))
                  (max right (g.gbox.gx+.g.gbox.gw-.fringe))
              | [] -> failwith "Text paint did not retain its glyph suffix" in
          let left,top,right = bounds scene.glyphs infinity infinity neg_infinity in
          labels:=(text,left,top,right,color)::!labels;
          ops)} in
      let h = Lui_host.create ~hooks ~layout:(module Lui_layout)
        ~measure:(fun id _ _ _ -> Some (Text_engine.measure (Lui_host.store (host ())) id ~scale))
        ~renderer:{Lui_host.name="table-parity-test";render=(fun _ -> Bytes.empty)}
        ~width:(int_of_float (600.*.scale)) ~height:(int_of_float (200.*.scale)) ~scale () in
      host_cell:=Some h;
      let registry = Lui_extension.registry () in
      Logseq_el.register_all registry;Logseq_katex.register registry;Logseq_codemirror.register registry;
      let inst_cell = ref None in
      let app = Lui_app.create_with_extensions (Lui_host.backend h (profile MacOS GenericHost))
        registry () (fun () () -> ()) (fun context _ _ ->
          let inst = Views_state.make ~sched:context.Lui_ui.ui_scheduler
            ~kind:Views_state.KAllPages ~feature:"all-pages" ~owner:Wire.Nil in
          let blocks = Hashtbl.create 1 in
          Hashtbl.add blocks "table-page" (Wire.Map
            [Wire.Keyword "block/uuid",Wire.Uuid "table-page";
             Wire.Keyword "block/name",Wire.String "Fixture page";
             Wire.Keyword "block/title",Wire.String "Fixture page"]);
          let state = {(Views_state.empty_vstate ()) with
            Views_state.columns=[(Views_table.page_title_column ());(Views_table.updated_column ())];
            sorting=[{Views_state.s_id="block/updated-at";s_asc=false}];
            blocks;loading=false;
            data=Views_wire.VFlat {rows=["table-page"];count=1;previews=Hashtbl.create 0;qprops=[]}} in
          let inst = {inst with Views_state.st=Signal.state context.Lui_ui.ui_scheduler state} in
          inst_cell:=Some inst;
          Lui_elements.column ~width:600 ~height:200 [Views_table.table_el inst state]) in
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        ignore (Lui_app.start app);ignore (Lui_app.flush app);ignore (Lui_host.repaint h);
        let store = Lui_host.store h and inst = Option.get !inst_cell in
        let ids = Lui_store.preorder store in
        let rect id = Option.get (Lui_host.layout_rect h id) in
        let has_class id name = match Lui_store.string_prop store id "style-class" with
          | Some s -> List.mem name (String.split_on_char ' ' s) | None -> false in
        let header = List.find (fun id -> has_class id "ls-table-header") ids
        and row = List.find (fun id -> has_class id "ls-table-row") ids in
        let header_rect = rect header and row_rect = rect row in
        expect "Native table header does not reserve its two grid lines"
          (abs_float (header_rect.h-.34.*.scale)<0.1);
        expect "Native table data rows differ from the reference's 33-point pitch"
          (abs_float (row_rect.h-.33.*.scale)<0.1);
        let label text = List.find (fun (s,_,_,_,_) -> s=text) !labels in
        List.iter (fun c ->
          let cell = List.find (fun id -> Lui_store.string_prop store id "accessibility-identifier"
            =Some (Views_table.header_cell_id inst c)) ids in
          let _,left,_,_,color = label c.Views_state.c_name in
          expect "Native table header ink is centered instead of following its leading inset"
            (left >= (rect cell).x+.7.*.scale && left <= (rect cell).x+.13.*.scale);
          expect "Native table header ink ignores its muted foreground"
            (Some color=Theme_vars.color_of "hsl(var(--muted-foreground))"))
          [(Views_table.page_title_column ());(Views_table.updated_column ())];
        let arrow = List.find (fun id -> Lui_store.kind store id="icon") ids in
        let _,_,_,right,_ = label (Views_table.updated_column ()).c_name in
        expect "Native sort arrow precedes or overlaps its column label"
          ((rect arrow).x >= right+.2.*.scale);
        let _,_,top,_,_ = label "Fixture page" in
        expect "Native table cell text is not centered in its 32-point content band"
          (top >= row_rect.y+.6.*.scale && top <= row_rect.y+.13.*.scale);
        let border = Option.get (Theme_vars.color_of "hsl(var(--border))") in
        let has_grid cast dx dy =
          List.exists (function
            | Lui_scene.Shadow s ->
                s.sinset && s.scolor=border && s.scast=cast
                && abs_float (s.srect.x-.cast.Lui_scene.x-.dx*.scale)<0.1
                && abs_float (s.srect.y-.cast.y-.dy*.scale)<0.1
            | _ -> false) (Lui_host.scene h).ops in
        expect "Native table header omits its top or bottom grid line"
          (has_grid header_rect 0. 1. && has_grid header_rect 0. (-1.));
        expect "Native table data row omits its bottom grid line"
          (has_grid row_rect 0. (-1.));
        List.iter (fun c ->
          let cell = List.find (fun id -> Lui_store.string_prop store id "accessibility-identifier"
            =Some (Views_table.header_cell_id inst c)) ids in
          expect "Native table header cell omits its trailing grid line"
            (has_grid (rect cell) (-1.) 0.);
          let target = Views_table.cell_id inst ~group_key:None "table-page" c.Views_state.c_id in
          let body = rect (List.find (fun id ->
            Lui_store.string_prop store id "accessibility-identifier" = Some target) ids) in
          expect "Table cells align with the header and leave a one-point row divider"
            (abs_float (body.x -. (rect cell).x) < 0.1
             && abs_float (body.w -. (rect cell).w) < 0.1
             && abs_float (body.y -. row_rect.y) < 0.1
             && abs_float (body.h -. 32. *. scale) < 0.1))
          [(Views_table.page_title_column ());(Views_table.updated_column ())])) [1.;2.]);
  List.iter prerr_endline (List.rev !failures);
  check "Native table geometry and paint parity" (!failures=[]);
  print_endline "native table geometry and paint parity: OK")

let () = with_test_entry (fun () ->
  let failures=ref [] in
  let expect label condition=if not condition then failures:=label::!failures in
  let previous_worker= !Runtime.worker and previous_model= !Runtime.read_model
  and previous_send= !Runtime.app_send and previous_flush= !Runtime.app_flush
  and previous_editor= !Editor_state.st and previous_fields= !Editor_state.field_sigs_opt
  and previous_sink= !Editor_sink.current
  and previous_pending= !Editor_state.pending_focus
  and previous_route= !Runtime.current_route and previous_page= !Runtime.current_page
  and previous_loaded= !Router.loaded_route and previous_loading= !Router.loading_route
  and previous_refresh=Runtime.hooks.refresh_after_ops
  and previous_properties=Runtime.hooks.refresh_property_areas in
  Fun.protect ~finally:(fun () ->
    Runtime.worker:=previous_worker;Runtime.read_model:=previous_model;
    Runtime.app_send:=previous_send;Runtime.app_flush:=previous_flush;
    Editor_state.st:=previous_editor;Editor_state.field_sigs_opt:=previous_fields;
    Editor_sink.current:=previous_sink;Editor_state.pending_focus:=previous_pending;Runtime.current_route:=previous_route;
    Runtime.current_page:=previous_page;Router.loaded_route:=previous_loaded;
    Router.loading_route:=previous_loading;Runtime.hooks.refresh_after_ops<-previous_refresh;
    Runtime.hooks.refresh_property_areas<-previous_properties) (fun () ->
    let refreshed ()=Subs_state.task_of_promise (Js.Promise.resolve ()) in
    Runtime.hooks.refresh_after_ops<-refreshed;Runtime.hooks.refresh_property_areas<-refreshed;
    List.iter (fun (exit,draft,rejected) ->
      reset_view_state ();
      let writes=ref [] and complete=ref (fun () -> ()) in
      Runtime.worker:=Some {Worker_client.invoke_fn=(fun method_ args ->
        if method_="thread-api/apply-outliner-ops" then begin
          writes:=args::!writes;
          let response=Js.Promise.make (fun ~resolve ~reject:_ ->
            complete:=(fun () -> resolve Wire.Nil [@u])) in
          Js.Promise.then_ (fun result ->
            if rejected || String.trim draft="Task" then failwith "Built-in title cannot be renamed";
            Js.Promise.resolve result) response
        end else Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()));
        on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
      let page=Option.get (Decode.page_of_summary (Wire.Map
        [Wire.kw "block/uuid",Wire.Uuid "title-edit-owner";
         Wire.kw "block/title",Wire.String "Task"])) in
      let model={Model.initial with repo=Some "title-edit-fixture";editing_title=true;
        route=Model.Page "title-edit-owner";route_page=Some page} in
      let store=Lui_store.create () in
      let backend={backend_profile=profile MacOS GenericHost;
        apply_batch=(fun batch -> Lui_store.apply_batch store batch;true)} in
      let registry=Lui_extension.registry () in
      Logseq_el.register_all registry;Logseq_katex.register registry;Logseq_codemirror.register registry;Logseq_editor.register registry;
      let app=Lui_app.create_with_extensions backend registry model
        (fun model action -> match action with
          | Action.Title_edit_done | Action.Title_edit_start -> Update.update model action
          | _ -> model)
        (fun context ms _ -> let open Lui_elements in
          Editor_state.ensure context;
          column [reactive (fun model -> Page.page_title_el model page) ms]) in
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        ignore (Lui_app.start app);ignore (Lui_app.flush app);
        Runtime.read_model:=(fun () -> Lui_app.model app);
        Runtime.app_send:=(fun action -> Lui_app.send app action);
        Runtime.app_flush:=(fun () -> ignore (Lui_app.flush app));
        let sink ()=List.find (fun id -> Lui_store.string_prop store id "accessibility-identifier"
          =Some "edit-block-title-edit-owner") (Lui_store.preorder store) in
        let focused=ref [] in
        Editor_sink.register {Editor_sink.no_impl with focus_input=(fun uuid ->
          focused:=(uuid,List.exists (fun id -> Lui_store.string_prop store id "accessibility-identifier"
            =Some ("edit-block-" ^ uuid)) (Lui_store.preorder store))::!focused)};
        let wrapper=List.find (fun id -> Lui_store.string_prop store id "accessibility-identifier"
          =Some "editor-edit-block-title-edit-owner") (Lui_store.preorder store) in
        if Lui_window.event_supported store wrapper (Appear wrapper) then
          ignore (Lui_app.dispatch_event app (Appear wrapper));
        ignore (Lui_app.flush app);
        expect "Title editors acquire focus only after their mounted surface appears"
          (!focused=["title-edit-owner",true]);
        let emit name fields=ignore (Lui_app.dispatch_event app
          (ExtensionEvent (sink (),Editor_sink.identifier,name,fields)));
          ignore (Lui_app.flush app) in
        let key ?(meta=false) name=emit "key" (String_map.empty
          |> String_map.add "key" (StringValue name)
          |> String_map.add "meta" (BoolValue meta)) in
        let replace text=key ~meta:true "a";emit "insert" (String_map.singleton "text" (StringValue text)) in
        if draft="Task" then replace "Temporary draft";
        replace draft;
        if exit="blur" then emit "blur" String_map.empty else key exit;
        let changed=String.trim draft<>"Task" in
        let displayed title = List.exists (fun id ->
          Lui_store.string_prop store id "text" = Some title) (Lui_store.preorder store) in
        if changed then
          expect (exit ^ " displays the submitted title in the exit frame, before any worker reply")
            (not (Lui_app.model app).Model.editing_title && displayed (String.trim draft)
             && not (displayed "Task"));
        for _=1 to 12 do Host.drain ();ignore (Lui_app.flush app) done;
        expect "Unchanged title exits must not invoke a worker rename"
          (List.length !writes=(if changed then 1 else 0));
        if changed then begin
          expect "Title exits stay closed while saving"
            (not (Lui_app.model app).Model.editing_title);
          expect "Only keyboard exits select the title"
            (Editor_state.String_set.mem "title-edit-owner" (Editor_state.selected ()) = (exit <> "blur"));
          expect "Changed title commits preserve Unicode and their target"
            (match !writes with
             | [[_;Wire.Array [Wire.Array [Wire.Keyword "rename-page";
                 Wire.Array [Wire.Uuid "title-edit-owner";Wire.String title]]];_]] -> title=String.trim draft
             | _ -> false)
        end;
        (!complete) ();
        for _=1 to 24 do Host.drain ();ignore (Lui_app.flush app) done;
        let reopen = changed && rejected && exit <> "blur" in
        expect "Only rejected keyboard edits recover focus"
          ((Lui_app.model app).Model.editing_title = reopen);
        if rejected && exit = "blur" then
          expect "Rejected blur restores the original title without taking focus"
            (displayed "Task" && not (displayed draft));
        if not reopen then begin
          expect "Completing a title exit removes its input surface"
            (not (List.exists (fun id -> Lui_store.string_prop store id "accessibility-identifier"
              =Some "edit-block-title-edit-owner") (Lui_store.preorder store)));
          if exit = "Enter" && not changed then begin
            Editor_keys.install_once ();
            let title_selected () = Editor_state.selection_active () in
            let tab ~alt ~shift =
              Platform.emit_event "keydown" (Js.Json.JObject
                [ "key", Js.Json.JString "Tab"; "code", Js.Json.JString "Tab"
                ; "altKey", Js.Json.JBoolean alt; "shiftKey", Js.Json.JBoolean shift ]);
              ignore (Lui_app.flush app);
              not !Platform.default_prevented in
            expect "Return leaves the title selected before traversal" (title_selected ());
            expect "Unbound Option–Tab keeps its default action"
              (tab ~alt:true ~shift:false && title_selected ());
            expect "Tab keeps its default action and releases title selection"
              (tab ~alt:false ~shift:false && not (title_selected ()));
            Editor_actions.select_single_in ~scope:"main" "title-edit-owner";
            expect "Shift–Tab keeps its default action and releases title selection"
              (tab ~alt:false ~shift:true && not (title_selected ()))
          end
        end
        else begin
          expect "A failed rename reopens the rejected draft"
            (match Edit_view.standalone_for_block "title-edit-owner" with
             | Some editor -> (editor.read_model ()).Edit_model.source = draft
             | None -> false);
          replace "Task";key "Escape";
          for _=1 to 12 do Host.drain ();ignore (Lui_app.flush app) done;
          expect "Reverting a rejected rename exits without retrying the invalid mutation"
            (not (Lui_app.model app).Model.editing_title && List.length !writes=1)
        end))
      ["Escape","Task",false;"Enter","Task",false;"blur","Task",false;
       "Escape","  Task  ",false;"Enter","café 中文 😀",false;"Escape","  Renamed  ",false;
       "blur","On blur",false;"blur","Rejected blur",true;"Escape","Rejected title",true]);
  List.iter prerr_endline (List.rev !failures);
  check "Title editor commits only changed titles and completes unchanged exits" (!failures=[]);
  print_endline "title editor commits only changed titles and completes unchanged exits: OK")

let () = with_test_entry (fun () ->
  let failures=ref [] in
  let expect message condition=if not condition then failures:=message::!failures in
  let previous_model= !Runtime.read_model and previous_worker= !Runtime.worker
  and previous_flush= !Runtime.app_flush and previous_editor= !Editor_state.st
  and previous_fields= !Editor_state.field_sigs_opt in
  Fun.protect ~finally:(fun () -> Runtime.read_model:=previous_model;Runtime.worker:=previous_worker;
    Runtime.app_flush:=previous_flush;Editor_state.st:=previous_editor;
    Editor_state.field_sigs_opt:=previous_fields) (fun () ->
    Runtime.worker:=Some {Worker_client.invoke_fn=(fun _ _ -> Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()));
      on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
    List.iter (fun scale -> List.iter (fun width -> List.iter (fun (icon,editing) ->
      reset_view_state ();
      let summary=Option.get (Decode.page_of_summary (Wire.Map
        [Wire.kw "block/uuid",Wire.Uuid "title-layout-owner";
         Wire.kw "block/title",Wire.String "Title layout"])) in
      let page={summary with Model.page_is_tag=icon && not editing;page_is_property=icon && editing;page_icon=(if icon then Some (Node_icon.tabler "star") else None)} in
      let model={Model.initial with repo=Some "title-layout-fixture";route_page=Some page;editing_title=editing} in
      Runtime.read_model:=(fun () -> model);
      let host=Lui_host.create ~hooks:Lui_paint.default_hooks ~layout:(module Lui_layout)
        ~measure:(fun _ text _ _ -> Some (float_of_int (String.length text)*.10.*.scale,54.*.scale))
        ~renderer:{Lui_host.name="page-title-layout-test";render=(fun _ -> Bytes.empty)}
        ~width:(int_of_float (width*.scale)) ~height:(int_of_float (200.*.scale)) ~scale () in
      let registry=Lui_extension.registry () in
      Logseq_el.register_all registry;Logseq_katex.register registry;Logseq_codemirror.register registry;Logseq_editor.register registry;
      let app=Lui_app.create_with_extensions (Lui_host.backend host (profile MacOS GenericHost))
        registry model (fun value () -> value) (fun _ _ _ ->
          Lui_elements.column ~gap:32 ~padding_horizontal:40
            ([Page.page_title_el model page] @ if icon then
              (Page.page_tabs_el model :: Right_sidebar_view.object_tabs_host (Sidebar_state.item_of_page page))
              else [])) in
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        ignore (Lui_app.start app);ignore (Lui_app.flush app);ignore (Lui_host.repaint host);
        Runtime.app_flush:=(fun () -> ignore (Lui_app.flush app));
        let store=Lui_host.store host in
        let ids=Lui_store.preorder store in
        let has_class id cls=match Lui_store.string_prop store id "style-class" with
          | Some classes -> List.mem cls (String.split_on_char ' ' classes) | None -> false in
        let find cls=List.find (fun id -> has_class id cls) ids in
        let rect id=Option.get (Lui_host.layout_rect host id) in
        let block=List.find (fun id -> Lui_store.string_prop store id "accessibility-identifier"
          =Some "ls-block-title-layout-owner") ids in
        let title=rect (find "ls-page-title") and row=rect (find "is-page-title-row")
        and inner=rect block in
        expect "Page titles omit the reference two-point top and bottom block padding"
          (abs_float (row.y-.inner.y-.2.*.scale)<0.1
           && abs_float (inner.y+.inner.h-.row.y-.row.h-.2.*.scale)<0.1);
        expect "Negative title margins must expand the row without losing its right edge"
          (abs_float (row.x-.title.x+.(if icon then 36. else 30.)*.scale)<0.1
           && abs_float (row.x+.row.w-.title.x-.title.w)<0.1);
        if icon then begin
          let panels=List.filter (fun id -> has_class id "ui__tabs-content") ids in
          expect "Main and sidebar object views both mount their content panel" (List.length panels=2);
          List.iter (fun id ->
            let rec panel_host node=if has_class node "page-tabs" then node
              else panel_host (Option.get (Lui_store.parent store node)) in
            let panel=rect id and container=rect (panel_host id) in
            expect "Object panels retain the reference eight-point top gap on both hosts"
              (abs_float (panel.y-.container.y-.8.*.scale)<0.1)) panels;
          let control=rect (find "ls-page-icon-btn") in
          expect "Page icon controls retain their reference square and top inset"
            (abs_float (control.w-.38.*.scale)<0.1 && abs_float (control.h-.38.*.scale)<0.1
             && abs_float (control.y-.row.y-.8.*.scale)<0.1)
        end)) [false,false;true,false;false,true;true,true]) [400.;1000.]) [1.;2.]);
  List.iter prerr_endline (List.rev !failures);
  check "Native page title padding, negative margins and icon geometry" (!failures=[]);
  print_endline "native page title padding, negative margins and icon geometry: OK")

let () = with_test_entry (fun () ->
  let failures = ref [] in
  let expect message condition = if not condition then failures:=message::!failures in
  let previous_ops = !Views_state.ops_ref in
  Views_view.install_ops ();
  let add_calls = ref [] in
  Views_state.install_ops {(Views_state.ops ()) with
    o_add_object=(fun inst -> add_calls:=inst.Views_state.id::!add_calls)};
  Fun.protect ~finally:(fun () -> Views_state.ops_ref:=previous_ops) (fun () ->
    List.iter (fun scale -> List.iter (fun width -> List.iter (fun count ->
      let host = Lui_host.create ~hooks:Lui_paint.default_hooks ~layout:(module Lui_layout)
        ~measure:(fun _ text _ _ -> Some (float_of_int (String.length text)*.7.*.scale,20.*.scale))
        ~renderer:{Lui_host.name="table-footer-test";render=(fun _ -> Bytes.empty)}
        ~width:(int_of_float (width*.scale)) ~height:(int_of_float (600.*.scale)) ~scale () in
      let registry = Lui_extension.registry () in
      Logseq_el.register_all registry;Logseq_katex.register registry;Logseq_codemirror.register registry;
      let instance = ref None in
      let app = Lui_app.create_with_extensions (Lui_host.backend host (profile MacOS GenericHost))
        registry () (fun () () -> ()) (fun context _ _ ->
          let inst = Views_state.make ~sched:context.Lui_ui.ui_scheduler
            ~kind:(Views_state.KPropertyPage "footer-owner") ~feature:"property-objects" ~owner:Wire.Nil in
          instance:=Some inst;
          let rows = List.init count (fun index -> "footer-row-" ^ string_of_int index) in
          Views_state.update inst (fun state -> {state with loading=false;
            columns=[Views_table.select_column ();Views_table.builtin_column "fixture/value" "Value" "string" ()];
            data=Views_wire.VFlat {rows;count;previews=Hashtbl.create 0;qprops=[]}});
          Lui_elements.column ~width:(int_of_float width) [Views_table.table_el inst (Views_state.get inst)]) in
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        ignore (Lui_app.start app);ignore (Lui_app.flush app);ignore (Lui_host.repaint host);
        let store = Lui_host.store host in
        let ids = Lui_store.preorder store in
        let rect id = Option.get (Lui_host.layout_rect host id) in
        let has_class id name = match Lui_store.string_prop store id "style-class" with
          | Some classes -> List.mem name (String.split_on_char ' ' classes) | None -> false in
        let caption = List.find (fun id -> Lui_store.string_prop store id "text"=Some (I18n.t "view/new")) ids in
        let control = Option.get (Lui_store.parent store caption) in
        let footer = Option.get (Lui_store.parent store control) in
        let content = Option.get (Lui_store.parent store footer) in
        let bottom = List.fold_left (fun bottom id ->
          if has_class id "ls-table-row" || has_class id "ls-table-header" then
            max bottom ((rect id).y+.(rect id).h) else bottom) 0. ids in
        expect "Native New footer overlaps the table header or data rows"
          ((rect footer).y >= bottom-.0.1);
        expect "Native New footer loses its eight-point trailing inset"
          (abs_float ((rect content).y+.(rect content).h-.(rect footer).y-.(rect footer).h-.8.*.scale)<0.1);
        expect "Native New footer does not span its table content width"
          (abs_float ((rect footer).x-.(rect content).x)<0.1
           && abs_float ((rect footer).w-.(rect content).w)<0.1);
        let before = List.length !add_calls in
        ignore (Lui_app.dispatch_event app (Press control));ignore (Lui_app.flush app);
        expect "Native New footer does not dispatch exactly once to its owning table"
          (List.length !add_calls=before+1 && List.hd !add_calls=(Option.get !instance).Views_state.id);
        if (rect control).y+.(rect control).h <= 600.*.scale then begin
          let module W = Lui_window in
          let rects=W.Rects.create () and ui=W.Ui.create () in
          W.Ui.set_scale ui scale;
          List.iter (fun id -> Option.iter (Hashtbl.replace rects id)
            (Lui_host.layout_rect host id)) ids;
          List.iter (fun fraction ->
            let r=rect control in
            let x=(r.x+.fraction*.r.w)/.scale and y=(r.y+.r.h/.2.)/.scale in
            let deliver actions=List.iter (function
              | W.Dispatch event -> ignore (Lui_app.dispatch_event app event)
              | _ -> ()) actions in
            let before=List.length !add_calls in
            deliver (W.Ui.handle ui store rects (W.Input.Button_down (x,y,W.Input.Left,1,W.Input.mods_none)));
            deliver (W.Ui.handle ui store rects (W.Input.Button_up (x,y,W.Input.Left,W.Input.mods_none)));
            ignore (Lui_app.flush app);
            expect "Native pointer click misses the visible New footer or dispatches twice"
              (List.length !add_calls=before+1 && List.hd !add_calls=(Option.get !instance).Views_state.id))
            [0.1;0.9]
        end))
      [0;1;3;80]) [400.;1000.]) [1.;2.]);
  List.iter prerr_endline (List.rev !failures);
  check "Native table New footer placement and owner dispatch" (!failures=[]);
  print_endline "native table New footer placement and owner dispatch: OK")

let () = with_test_entry (fun () ->
  let failures=ref [] in
  let expect message condition=if not condition then failures:=message::!failures in
  let previous_worker= !Runtime.worker and previous_read= !Runtime.read_model
  and previous_flush= !Runtime.app_flush and previous_send= !Runtime.app_send
  and previous_sidebar= !Sidebar_state.st_ref and previous_ms= !Sidebar_state.model_signal
  and previous_editor= !Editor_state.st and previous_fields= !Editor_state.field_sigs_opt
  and previous_sources= !Editor_state.extra_sources and previous_ops= !Views_state.ops_ref
  and previous_page= !Runtime.current_page in
  Fun.protect ~finally:(fun () ->
    Runtime.worker:=previous_worker;Runtime.read_model:=previous_read;
    Runtime.app_flush:=previous_flush;Runtime.app_send:=previous_send;
    Sidebar_state.st_ref:=previous_sidebar;Sidebar_state.model_signal:=previous_ms;
    Editor_state.st:=previous_editor;Editor_state.field_sigs_opt:=previous_fields;
    Editor_state.extra_sources:=previous_sources;Views_state.ops_ref:=previous_ops;
    Runtime.current_page:=previous_page;Editor_actions.cancel_pending_focus ()) (fun () ->
    List.iter (fun (property_type,header,leave_page) ->
      reset_view_state ();Editor_state.extra_sources:=[];
      let page=Option.get (Decode.page_of_summary (Wire.Map
        [Wire.kw "block/uuid",Wire.Uuid "new-property-owner";
         Wire.kw "block/title",Wire.String "Owner"])) in
      Runtime.current_page:=Some {page with Model.page_add_object=true};
      let writes=ref [] and placeholder_reads=ref 0 and inserted=ref None and complete=ref (fun () -> ()) in
      let map values=Wire.Map (List.map (fun (key,value) -> Wire.kw key,value) values) in
      let property=map ["block/uuid",Wire.Uuid "new-property-owner";
        "db/ident",Wire.Keyword "fixture/value";
        "logseq.property/type",Wire.Keyword property_type] in
      Runtime.worker:=Some {Worker_client.invoke_fn=(fun method_ args ->
        match method_,args with
        | "thread-api/pull",[_;_;Wire.Keyword "logseq.property/empty-placeholder"] ->
            incr placeholder_reads;Js.Promise.resolve (map ["db/id",Wire.Int 99])
        | "thread-api/pull",[_;_;Wire.Array [Wire.Keyword "block/uuid";Wire.Uuid uuid]] ->
            Js.Promise.resolve (if uuid="new-property-owner" then property
              else map ["block/uuid",Wire.Uuid uuid;"block/page",Wire.Int 10])
        | "thread-api/apply-outliner-ops",[_;Wire.Array [Wire.Array
            [Wire.Keyword "insert-blocks";Wire.Array [Wire.List [block];Wire.Uuid owner;_]]];_] ->
            writes:=(owner,block)::!writes;
            inserted:=Wire.map_get_uuid block "block/uuid";Js.Promise.resolve Wire.Nil
        | "thread-api/get-blocks",[_;Wire.Array [request]] ->
            let uuid=Option.get (Wire.get request "id") in
            Js.Promise.make (fun ~resolve ~reject:_ -> complete:=(fun () ->
              resolve (Wire.Array [map ["id",uuid;"block",map ["block/uuid",uuid;
                "db/id",Wire.Int 101;"block/title",Wire.String ""];"children",Wire.Array []]]) [@u]))
        | "thread-api/get-block-parents",_ -> Js.Promise.resolve (Wire.Array [])
        | "thread-api/get-render-snapshots",_ ->
            Js.Promise.resolve (Wire.Map [Wire.kw "slots",Wire.Map []])
        | "thread-api/get-class-properties",_ | "thread-api/get-all-properties",_
        | "thread-api/pull-many",_ -> Js.Promise.resolve (Wire.Array [])
        | _ -> failwith ("Unexpected New object fixture request: " ^ method_));
        on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
      let host=Lui_host.create ~hooks:Lui_paint.default_hooks ~layout:(module Lui_layout)
        ~measure:(fun _ text _ _ -> Some (float_of_int (String.length text)*.7.,20.))
        ~renderer:{Lui_host.name="property-new-test";render=(fun _ -> Bytes.empty)}
        ~width:1000 ~height:600 ~scale:1. () in
      let registry=Lui_extension.registry () in
      Logseq_el.register_all registry;Logseq_katex.register registry;Logseq_codemirror.register registry;
      Views_view.install_ops ();
      let sidebar=ref None and model=ref {Model.initial with repo=Some "new-object-fixture";
        route=Model.Page "new-property-owner";right_sidebar_open=false} in
      let app=Lui_app.create_with_extensions (Lui_host.backend host (profile MacOS GenericHost))
        registry !model (fun value () -> value) (fun context ms _ ->
          Editor_state.ensure context;
          let state value=Signal.state context.Lui_ui.ui_scheduler value in
          let st:Sidebar_state.t={favorites=state [];home_page=state None;favorite_drop=state None;recents=state [];nav_checked=state [];
            nav_tag_uuids=state [];items=state [];block_sources=Hashtbl.create 8;open_menu=state "";groups_collapsed=state [];
            left_width=state 246.;right_fraction=state 0.3;viewport_w=state 1000.;
            restored_repo=ref None;restoring=ref true;history_repo=ref None;history_state=ref None} in
          sidebar:=Some st;Sidebar_state.st_ref:=Some st;Sidebar_state.model_signal:=Some ms;
          Sidebar_state.bind_editor_sources st context;
          let inst=Views_state.make ~sched:context.Lui_ui.ui_scheduler
            ~kind:(if property_type="tag" then Views_state.KTagPage "new-property-owner"
              else Views_state.KPropertyPage "new-property-owner") ~feature:"property-objects"
            ~owner:(Wire.Uuid "new-property-owner") in
          Views_state.update inst (fun state -> {state with loading=false;
            columns=[Views_table.builtin_column "fixture/value" "Value" property_type ()]});
          Lui_elements.column [Views_head.render_head inst;Views_table.add_row_footer inst]) in
      Fun.protect ~finally:(fun () -> Editor_actions.cancel_pending_focus ();ignore (Lui_app.dispose app)) (fun () ->
        ignore (Lui_app.start app);ignore (Lui_app.flush app);
        Runtime.read_model:=(fun () -> !model);Runtime.app_flush:=(fun () -> ignore (Lui_app.flush app));
        let opens=ref 0 in
        Runtime.app_send:=(function
          | Action.Toggle_right_sidebar ->
              incr opens;
              model := { !model with right_sidebar_open = not (!model).right_sidebar_open };
              true
          | _ -> false);
        let store=Lui_host.store host in
        let ids=Lui_store.preorder store in
        let control=if header then List.find (fun id -> Lui_store.string_prop store id
            "accessibility-label"=Some (I18n.t "node/new")) ids
          else Option.get (Lui_store.parent store (List.find (fun id ->
            Lui_store.string_prop store id "text"=Some (I18n.t "view/new")) ids)) in
        ignore (Lui_app.dispatch_event app (Press control));ignore (Lui_app.flush app);
        for _=1 to 12 do Host.drain ();ignore (Lui_app.flush app) done;
        expect "Table New inserts exactly one object under its owner"
          (match !writes with [(owner,_)]->owner="new-property-owner" | _ -> false);
        expect "Table New preserves property defaults and class tags"
          (match !writes with [(_,block)]->Wire.get block "fixture/value"=
            (if property_type="tag" then None
              else Some (if property_type="checkbox" then Wire.Bool false else Wire.Int 99))
            && Wire.get block "block/tags"=
              (if property_type="tag" then Some (Wire.Array [Wire.Array
                [Wire.kw "block/uuid";Wire.Uuid "new-property-owner"]]) else None) | _ -> false);
        expect "Table New resolves an empty placeholder only for non-checkbox properties"
          (!placeholder_reads=(if property_type="checkbox" || property_type="tag" then 0 else 1));
        expect "Table New opens its sidebar once" (!opens=1);
        expect "Table New waits for loaded sidebar blocks before editing"
          (Editor_state.editing ()=None && Runtime.signal_get (Option.get !sidebar).items=[]);
        if leave_page then model:={!model with route=Model.Journals};
        (!complete) ();
        for _=1 to 20 do Host.drain ();ignore (Lui_app.flush app) done;
        expect "Table New loads its actual block into the sidebar"
          (match Runtime.signal_get (Option.get !sidebar).items,!inserted with
           | [item],Some uuid -> item.Sidebar_state.uuid=Some uuid
             && List.exists (fun block -> block.Model.block_uuid=Some uuid) item.blocks
           | _ -> false);
        expect "Table New edits the loaded sidebar block without stealing focus after navigation"
          (match Editor_state.editing (),!inserted with
           | None,_ -> leave_page
           | Some editing,Some uuid -> not leave_page && editing.Editor_state.uuid=uuid
               && editing.scope=Sidebar_state.item_scope (List.hd (Runtime.signal_get (Option.get !sidebar).items))
               && editing.model.Edit_model.source=""
           | _ -> false))) ["number",false,false;"checkbox",true,false;"string",true,true;
      "tag",false,false;"tag",true,false]);
  List.iter prerr_endline (List.rev !failures);
  check "Table New creates and edits objects through the sidebar lifecycle" (!failures=[]);
  print_endline "table New creates and edits objects through the sidebar lifecycle: OK")

let () = with_test_entry (fun () ->
  let module A = Lui_window.Assembly in
  let module W = Lui_window in
  let failures = ref [] in
  let expect message condition = if not condition then failures:=message::!failures in
  let old_sidebar = !Sidebar_state.st_ref and old_sidebar_model = !Sidebar_state.model_signal in
  Fun.protect ~finally:(fun () ->
    Sidebar_state.st_ref:=old_sidebar;
    Sidebar_state.model_signal:=old_sidebar_model) (fun () ->
    List.iter (fun scale ->
      let surface_cell = ref None in
      let surface () = Option.get !surface_cell in
      let engine = lazy (Text_engine.create ~scene:(fun () -> Lui_host.scene (A.host (surface ())))
        ~scale:(fun () -> scale) ~store:(fun () -> A.store (surface ()))) in
      let surface = A.create ~layout:(module Lui_layout) ~scale_cell:(ref scale)
        ~text:{measure=(fun id text -> Text_engine.measure_text (Lazy.force engine) id text);
          text_ops=(fun id r color text -> Text_engine.text_ops (Lazy.force engine) id r color text);
          hit_text=(fun _ _ ~lx:_ ~ly:_ ~lw:_ ~lh:_ -> 0);
          caret_ops=(fun _ _ ~lw:_ ~lh:_ ->
            {W.Ui.c_before=Fun.id;c_after=Fun.id;c_up=Fun.id;c_down=Fun.id;
             c_rect=(fun _ -> 0.,0.,20.*.scale)})}
        ~renderer:{Lui_host.name="table-scroll-test";render=(fun _ -> Bytes.empty)}
        ~width:(int_of_float (846.*.scale)) ~height:(int_of_float (200.*.scale)) () in
      surface_cell:=Some surface;
      let registry = Lui_extension.registry () in
      Logseq_el.register_all registry;Logseq_katex.register registry;Logseq_codemirror.register registry;
      let inst_cell = ref None in
      let app = Lui_app.create_with_extensions (A.backend surface (profile MacOS GenericHost))
        registry {Model.initial with left_sidebar_open=true;right_sidebar_open=false}
        (fun model () -> model) (fun context model _ ->
          let state value = Signal.state context.Lui_ui.ui_scheduler value in
          let sidebar : Sidebar_state.t =
            {favorites=state [];home_page=state None;favorite_drop=state None;recents=state [];nav_checked=state [];nav_tag_uuids=state [];
             items=state [];block_sources=Hashtbl.create 8;open_menu=state "";groups_collapsed=state [];
             left_width=state 246.;right_fraction=state 0.3;viewport_w=state 1140.;
             restored_repo=ref None;restoring=ref true;history_repo=ref None;history_state=ref None} in
          Sidebar_state.st_ref:=Some sidebar;Sidebar_state.model_signal:=Some model;
          let inst = Views_state.make ~sched:context.Lui_ui.ui_scheduler
            ~kind:Views_state.KAllPages ~feature:"all-pages" ~owner:Wire.Nil in
          let blocks = Hashtbl.create 1 in
          Hashtbl.add blocks "scroll-page" (Wire.Map
            [Wire.Keyword "block/uuid",Wire.Uuid "scroll-page";
             Wire.Keyword "block/name",Wire.String "Scrollable page";
             Wire.Keyword "block/title",Wire.String "Scrollable page"]);
          let view = {(Views_state.empty_vstate ()) with
            Views_state.columns=[(Views_table.select_column ());(Views_table.page_title_column ());
              (Views_table.refs_count_column ());(Views_table.tags_column ());(Views_table.created_column ());
              (Views_table.updated_column ())];blocks;loading=false;
            data=Views_wire.VFlat {rows=["scroll-page"];count=1;previews=Hashtbl.create 0;qprops=[]}} in
          let inst = {inst with Views_state.st=state view} in
          inst_cell:=Some inst;
          Lui_elements.column ~grow:1. ~min_width:0
            [Lui_elements.scroll ~orientation:`vertical ~grow:1.
              [Lui_elements.column ~min_width:0 [Views_table.table_el inst view]]]) in
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        ignore (Lui_app.start app);ignore (Lui_app.flush app);ignore (A.store_changed surface);
        ignore (A.repaint surface);
        let store = A.store surface and ui = A.ui surface in
        let ids = Lui_store.preorder store and inst = Option.get !inst_cell in
        let horizontal = List.find (fun id -> Lui_store.kind store id="scroll"
          && Lui_store.string_prop store id "orientation"=Some "horizontal") ids in
        let vertical = List.find (fun id -> Lui_store.kind store id="scroll" && id<>horizontal) ids in
        let header c = List.find (fun id -> Lui_store.string_prop store id "accessibility-identifier"
          =Some (Views_table.header_cell_id inst c)) ids in
        let rect id = W.Rects.get (A.rects surface) id in
        let title = header (Views_table.page_title_column ())
        and updated = header (Views_table.updated_column ()) in
        expect "Narrow tables must preserve the reference's 360-point title column"
          (abs_float ((rect title).w-.360.*.scale)<0.1);
        expect "The table scroller expands instead of remaining inside its viewport"
          (abs_float ((rect horizontal).w-.846.*.scale)<0.1);
        expect "Narrow tables must expose their natural horizontal overflow"
          (abs_float (W.Ui.scroll_cap_x ui horizontal-.226.*.scale)<1.1*.scale);
        expect "Nested table overflow must not scroll the outer page horizontally"
          (W.Ui.scroll_cap_x ui vertical=0.);
        expect "The table scrollbar must be hidden before interaction"
          (not (W.Ui.scrollbar_visible ui horizontal));
        let before = rect updated and viewport = rect horizontal in
        ignore (A.handle surface (W.Input.Move
          ((viewport.x+.viewport.w-.10.*.scale)/.scale,(viewport.y+.16.*.scale)/.scale)));
        ignore (A.handle surface (W.Input.Wheel (2000.,0.)));ignore (A.repaint surface);
        let offset = W.Ui.scroll_offset_x ui horizontal and final = rect updated in
        expect "Horizontal wheel input does not reach the final table column"
          (offset>200.*.scale && abs_float (before.x-.final.x-.offset)<0.1);
        expect "The final table header stays clipped after horizontal scrolling"
          (final.x>=viewport.x && final.x+.final.w<=viewport.x+.viewport.w+.1.);
        expect "The final table header is not hit-testable after horizontal scrolling"
          (List.mem updated (W.hit_path store (A.rects surface)
            ~x:(final.x+.10.*.scale) ~y:(final.y+.10.*.scale)));
        Lui_host.resize (A.host surface) ~width:(int_of_float (1146.*.scale))
          ~height:(int_of_float (200.*.scale)) ~scale;
        ignore (A.repaint surface);
        expect "Widening a table must clear its obsolete horizontal scroll range"
          (W.Ui.scroll_cap_x ui horizontal=0. && W.Ui.scroll_offset_x ui horizontal=0.);
        expect "Window resize must preserve the natural title-column width"
          (abs_float ((rect title).w-.360.*.scale)<0.1))) [1.;2.]);
  List.iter prerr_endline (List.rev !failures);
  check "Native nested table horizontal scrolling" (!failures=[]);
  print_endline "native nested table horizontal scrolling: OK")

let () = with_test_entry (fun () ->
  let module A = Lui_window.Assembly in
  let module W = Lui_window in
  let failures = ref [] in
  let expect message condition = if not condition then failures:=message::!failures in
  let previous_popups = !Views_popup.open_popups
  and previous_stack = !Views_popup.stack_cells and previous_open = !Views_popup.open_cells in
  let previous_dialogs = !Dialogs_state.st in
  List.iter (fun scale ->
    Views_popup.open_popups:=[];Views_popup.stack_cells := [];Views_popup.open_cells := [];
    Dialogs_state.st := None;
    let surface_cell = ref None and painted = ref [] and drawn_text = ref [] and inst_cell = ref None in
    let surface () = Option.get !surface_cell in
    let engine = lazy (Text_engine.create ~scene:(fun () -> Lui_host.scene (A.host (surface ())))
      ~scale:(fun () -> scale) ~store:(fun () -> A.store (surface ()))) in
    let module Measured_layout = struct
      include Lui_layout
      let sync ?scale:layout_scale ?measure:_ ?text_flow ?image_measure ?hidden ?ctx_anchor ?vport ?anchor_shift ~width ~height layout store =
        let measure id text offered_width _ =
          let measured = Text_engine.measure_text ~width:(Host_interaction.measure_width offered_width)
            (Lazy.force engine) id text in
          Some (Text_engine.pad_size store id ~scale measured) in
        Lui_layout.sync ?scale:layout_scale ~measure ?text_flow ?image_measure ?hidden ?ctx_anchor ?vport ?anchor_shift ~width ~height layout store
    end in
    let surface = A.create ~layout:(module Measured_layout) ~scale_cell:(ref scale)
      ~text:{measure=(fun id text -> Text_engine.measure_text (Lazy.force engine) id text);
        text_ops=(fun id r color text -> drawn_text:=(id,text)::!drawn_text;
          Text_engine.text_ops (Lazy.force engine) id r color text);
        hit_text=(fun _ _ ~lx:_ ~ly:_ ~lw:_ ~lh:_ -> 0);
        caret_ops=(fun _ _ ~lw:_ ~lh:_ ->
          {W.Ui.c_before=Fun.id;c_after=Fun.id;c_up=Fun.id;c_down=Fun.id;
           c_rect=(fun _ -> 0.,0.,20.*.scale)})}
      ~renderer:{Lui_host.name="table-selection-test";render=(fun scene -> painted:=scene.Lui_scene.ops;Bytes.empty)}
      ~width:(int_of_float (600.*.scale)) ~height:(int_of_float (600.*.scale)) () in
    surface_cell:=Some surface;Lui_host.set_reduced_motion (A.host surface) true;
    let registry = Lui_extension.registry () in
    Logseq_el.register_all registry;Logseq_katex.register registry;Logseq_codemirror.register registry;
    let app = Lui_app.create_with_extensions (A.backend surface (profile MacOS GenericHost))
      registry () (fun () () -> ()) (fun context _ _ ->
        let inst = Views_state.make ~sched:context.Lui_ui.ui_scheduler
          ~kind:Views_state.KAllPages ~feature:"all-pages" ~owner:Wire.Nil in
        let blocks = Hashtbl.create 2 in
        List.iter (fun uuid -> Hashtbl.add blocks uuid (Wire.Map
          [Wire.Keyword "block/uuid",Wire.Uuid uuid;
           Wire.Keyword "block/name",Wire.String uuid;Wire.Keyword "block/title",Wire.String uuid]))
          ["row-a";"row-b"];
        let view = {(Views_state.empty_vstate ()) with
          Views_state.columns=[(Views_table.select_column ());(Views_table.page_title_column ())];blocks;loading=false;
          data=Views_wire.VFlat {rows=["row-a";"row-b"];count=2;previews=Hashtbl.create 0;qprops=[]}} in
        let inst = {inst with Views_state.st=Signal.state context.Lui_ui.ui_scheduler view} in
        inst_cell:=Some inst;
        let model = Signal.constant context.Lui_ui.ui_scheduler (!(Runtime.read_model) ()) in
        Lui_elements.column ~grow:1. ~min_width:0
          [Views_table.table_el inst view;Views_popup.layer;Dialogs_view.render model]) in
    Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
      ignore (Lui_app.start app);ignore (Lui_app.flush app);ignore (A.store_changed surface);
      ignore (A.repaint surface);
      let store = A.store surface and inst = Option.get !inst_cell in
      let find key = List.find (fun id -> Lui_store.string_prop store id "accessibility-identifier"=Some key)
        (Lui_store.preorder store) in
      let header = find "header-checkbox" and first = find "row-a-checkbox" and second = find "row-b-checkbox" in
      let rect id = W.Rects.get (A.rects surface) id in
      let visible id =
        let r = rect id in
        let square = Lui_scene.rect (r.x+.(r.w-.16.*.scale)/.2.)
          (r.y+.(r.h-.16.*.scale)/.2.) (16.*.scale) (16.*.scale) in
        List.exists (function Lui_scene.Fill f -> f.frect=square && f.fopacity>0.9 | _ -> false) !painted in
      let selected () = Views_state.Sset.of_list (Views_table.selected_uuids inst) in
      let apply actions =
        List.iter (function W.Dispatch event -> ignore (Lui_app.dispatch_event app event) | _ -> ()) actions;
        ignore (Lui_app.flush app);ignore (A.store_changed surface);ignore (A.repaint surface) in
      let click id =
        let r = rect id in
        let x = r.x/.scale+.2. and y = r.y/.scale+.2. in
        apply (A.handle surface (W.Input.Move (x,y)));
        apply (A.handle surface (W.Input.Button_down (x,y,W.Input.Left,1,W.Input.mods_none)));
        let actions = A.handle surface (W.Input.Button_up (x,y,W.Input.Left,W.Input.mods_none)) in
        let toggles = List.filter (function W.Dispatch (ToggleChanged (target,_)) -> target=id | _ -> false) actions in
        expect "A selection-region click must emit exactly one toggle" (List.length toggles=1);
        apply actions in
      List.iter (fun id ->
        let r = rect id in
        expect "Table checkboxes must expose the full 32-point selection region"
          (r.w=32.*.scale && r.h=32.*.scale)) [header;first;second];
      expect "Unselected table checkboxes must be hidden at rest"
        (not (visible header || visible first || visible second));
      let r = rect first in
      apply (A.handle surface (W.Input.Move (r.x/.scale+.2.,r.y/.scale+.2.)));
      expect "Hovering the selection-region edge must reveal its centered checkbox" (visible first);
      expect "Hovering one selection region reveals unrelated checkboxes" (not (visible header || visible second));
      click first;
      expect "Clicking the selection-region edge does not select the row"
        (Views_state.Sset.elements (selected ())=["row-a"]);
      let bar = List.find (fun id -> Lui_store.string_prop store id "style-class"=Some "table-action-bar")
        (Lui_store.preorder store) in
      let bar_rect = rect bar and header_rect = rect header in
      expect "The selection toolbar overlaps its select-all control or data rows"
        (abs_float (bar_rect.x-.header_rect.x-.32.*.scale)<0.1
         && abs_float (bar_rect.y-.header_rect.y)<0.1
         && abs_float (bar_rect.h-.32.*.scale)<0.1);
      let actions = Lui_store.preorder store |> List.filter (fun id -> Lui_store.kind store id="button"
        && Lui_store.string_prop store id "accessibility-label"<>Some (I18n.t "ui/cancel")
        && let rec inside id = match Lui_store.parent store id with
          | None -> false | Some parent -> parent=bar || inside parent in inside id) in
      expect "The page selection toolbar must expose all five bulk actions" (List.length actions=5);
      let snapshot = Views_state.get inst in
      let context = Views_state.ctx_of inst in
      let revision = (Runtime.model ()).Model.context_revision in
      let repo = Runtime.repo () and route = Runtime.route () in
      let gen = !(inst.Views_state.data_gen) in
      let current () =
        let state = Views_state.get inst in
        (Runtime.model ()).Model.context_revision = revision
        && Runtime.repo () = repo && Runtime.route () = route
        && Views_state.fetch_fresh inst gen
        && state.Views_state.view_uuid = snapshot.Views_state.view_uuid
        && Views_state.ctx_of inst = context
        && state.Views_state.table_selection_epoch = snapshot.Views_state.table_selection_epoch
      in
      Views_table.delete_selected inst snapshot current ();
      drawn_text:=[]; apply [];
      let confirmation = List.find (fun id ->
        Lui_store.string_prop store id "style-class"=Some "ui__alert-dialog-content")
        (Lui_store.preorder store) in
      let rec in_confirmation id = match Lui_store.parent store id with
        | None -> false | Some parent -> parent=confirmation || in_confirmation parent in
      let dialog_rect=rect confirmation and headline=find "ls-confirm-title" in
      expect "A page deletion dialog exceeds its narrow viewport"
        (dialog_rect.x>=16.*.scale && dialog_rect.x+.dialog_rect.w<=584.*.scale+.0.1);
      expect "A page deletion headline must wrap within its available width" ((rect headline).h>=48.*.scale);
      List.iter (fun value ->
        expect ("Page deletion confirmation must paint " ^ value)
          (List.exists (fun (id,text) -> in_confirmation id && text=value) !drawn_text))
        [I18n.t "page.delete/batch-confirm-title"; "1. row-a"; I18n.total 1;
         I18n.t "page.delete/incoming-links-warning"];
      let cancel = List.find (fun id -> Lui_store.kind store id="button"
        && Lui_store.string_prop store id "text"=Some (I18n.t "ui/cancel") && in_confirmation id)
        (Lui_store.preorder store) in
      apply [W.Dispatch (Press cancel)];
      expect "Cancelling page deletion changes the selected rows"
        (Views_state.Sset.elements (selected ())=["row-a"]);
      apply (A.handle surface (W.Input.Move (580.,180.)));
      expect "A selected row loses its checkbox after the pointer leaves" (visible first);
      expect "An unselected row reveals its checkbox after another row is selected" (not (visible second));
      (* A mixed header first selects all; a checked header clears the selection. *)
      click header;
      click header;
      expect "The select-all region does not clear the selection" (Views_state.Sset.is_empty (selected ()));
      click header;
      expect "The select-all region does not select every row"
        (Views_state.Sset.elements (selected ())=["row-a";"row-b"]);
      apply (A.handle surface (W.Input.Move (580.,180.)));
      expect "Select-all does not reveal both selected checkboxes" (visible first && visible second);
      expect "Clicking select-all must focus its checkbox" (W.Ui.focused (A.ui surface)=header);
      apply (A.handle surface (W.Input.Key_down (W.Input.Space,W.Input.mods_none,false)));
      expect "Space after a select-all click must clear the selection" (Views_state.Sset.is_empty (selected ()));
      W.Ui.set_focused (A.ui surface) store 0;
      apply (A.handle surface (W.Input.Key_down (W.Input.Tab,W.Input.mods_none,false)));
      expect "Tab from an unfocused table must focus select-all" (W.Ui.focused (A.ui surface)=header);
      apply (A.handle surface (W.Input.Key_down (W.Input.Space,W.Input.mods_none,false)));
      expect "Space after Tab must select every row"
        (Views_state.Sset.elements (selected ())=["row-a";"row-b"]);
      expect "Selection updates replace checkbox identities" (find "header-checkbox"=header && find "row-a-checkbox"=first))
    ) [1.;2.];
  Views_popup.open_popups:=previous_popups;Views_popup.stack_cells:=previous_stack;Views_popup.open_cells:=previous_open;
  Dialogs_state.st := previous_dialogs;
  List.iter prerr_endline (List.rev !failures);
  check "Native table selection geometry, visibility and input" (!failures=[]);
  print_endline "native table selection geometry, visibility and input: OK")

let () =
  with_test_entry (fun () ->
      let module A = Lui_window.Assembly in
      let module W = Lui_window in
      let previous_worker = !Runtime.worker
      and previous_model = !Runtime.read_model
      and previous_flush = !Runtime.app_flush
      and previous_popups = !Views_popup.open_popups
      and previous_stack = !Views_popup.stack_cells
      and previous_open = !Views_popup.open_cells
      and previous_host_op = !Host.host_op in
      Fun.protect
        ~finally:(fun () ->
          Runtime.worker := previous_worker;
          Runtime.read_model := previous_model;
          Runtime.app_flush := previous_flush;
          Views_popup.open_popups := previous_popups;
          Views_popup.stack_cells := previous_stack;
          Views_popup.open_cells := previous_open;
          Host.host_op := previous_host_op)
        (fun () ->
          (Runtime.read_model :=
             fun () -> { Model.initial with repo = Some "native-date-scroll";
               graph_config=Wire.Map [Wire.kw "start-of-week",Wire.Int 0] });
          Runtime.worker :=
            Some
              {
                Worker_client.invoke_fn =
                  (fun name _ ->
                    if name <> "thread-api/get-view-filter-data" then
                      failwith ("Unexpected date-scroll request: " ^ name);
                    Js.Promise.resolve
                      (Wire.Map
                         [ (Wire.kw "value-source", Wire.Keyword "timestamp") ]));
                on_message = (fun _ _ -> ());
                dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ());
              };
          List.iter
            (fun scale ->
              Views_popup.open_popups := [];
              Views_popup.stack_cells := [];
              Views_popup.open_cells := [];
              let surface_cell = ref None and instance = ref None in
              let surface () = Option.get !surface_cell in
              let engine =
                lazy
                  (Text_engine.create
                     ~scene:(fun () -> Lui_host.scene (A.host (surface ())))
                     ~scale:(fun () -> scale)
                     ~store:(fun () -> A.store (surface ())))
              in
              let module Measured_layout = struct
                include Lui_layout

                let sync ?scale:layout_scale ?measure:_ ?text_flow ?image_measure ?hidden ?ctx_anchor
                    ?vport ?anchor_shift ~width ~height layout store =
                  let measure id text offered_width _ =
                    Some
                      (Text_engine.pad_size store id ~scale
                         (Text_engine.measure_text
                            ~width:
                              (Host_interaction.measure_width offered_width)
                            (Lazy.force engine) id text))
                  in
                  Lui_layout.sync ?scale:layout_scale ~measure ?text_flow ?image_measure ?hidden
                    ?ctx_anchor ?vport ?anchor_shift ~width ~height layout store
              end in
              let surface =
                A.create
                  ~layout:(module Measured_layout)
                  ~scale_cell:(ref scale)
                  ~text:
                    {
                      measure =
                        (fun id text ->
                          Text_engine.measure_text (Lazy.force engine) id text);
                      text_ops =
                        (fun id r color text ->
                          Text_engine.text_ops (Lazy.force engine) id r color
                            text);
                      hit_text = (fun _ _ ~lx:_ ~ly:_ ~lw:_ ~lh:_ -> 0);
                      caret_ops =
                        (fun _ _ ~lw:_ ~lh:_ ->
                          {
                            W.Ui.c_before = Fun.id;
                            c_after = Fun.id;
                            c_up = Fun.id;
                            c_down = Fun.id;
                            c_rect = (fun _ -> (0., 0., 20. *. scale));
                          });
                    }
                  ~renderer:
                    {
                      Lui_host.name = "date-popup-scroll-test";
                      render = (fun _ -> Bytes.empty);
                    }
                  ~width:(int_of_float (1080. *. scale))
                  ~height:(int_of_float (350. *. scale))
                  ()
              in
              surface_cell := Some surface;
              Lui_host.set_reduced_motion (A.host surface) true;
              let app =
                Lui_app.create
                  (A.backend surface (profile MacOS GenericHost))
                  ()
                  (fun () () -> ())
                  (fun context _ _ ->
                    instance :=
                      Some
                        (Views_state.make ~sched:context.Lui_ui.ui_scheduler
                           ~kind:Views_state.KAllPages
                           ~feature:"native-date-scroll" ~owner:Wire.Nil);
                    Lui_elements.column ~grow:1. ~margin_top:82
                      [
                        Lui_elements.row ~main:`end_ ~margin_right:100
                          [
                            Ui_components.icon_button ~icon:(Icons.name_ref "x") ~variant:`ghost ~size:`icon
                              ~label:(I18n.t "ui/close")
                              ~accessibility_identifier:
                                "native-date-scroll-anchor"
                              [];
                          ];
                        Views_popup.layer;
                      ])
              in
              Fun.protect
                ~finally:(fun () ->
                  Views_popup.close_all ();
                  ignore (Lui_app.dispose app))
                (fun () ->
                  ignore (Lui_app.start app);
                  ignore (Lui_app.flush app);
                  ignore (A.store_changed surface);
                  let store = A.store surface and ui = A.ui surface in
                  let requests=Queue.create () in
                  let env : Host_requests.env = {
                    store;ui;rects=A.rects surface;rect_of=W.Rects.get (A.rects surface);
                    scale=(fun () -> scale);measure=(fun _ _ -> 0.,0.);
                    image_size_of = (fun _ -> None);
                    text_flow=(fun _ -> None);text_layout=(fun _ _ -> failwith "Unexpected date picker text layout");
                    apply_batch=(fun _ -> ());apply_actions=(fun _ -> ());set_ime_rect=(fun _ -> ());
                    focused_text_input=(fun _ -> ());toggle_native_performance=(fun () -> ());
                    repaint=(fun () -> ())} in
                  Host.host_op := (fun kind payload ->
                    let prefix="measure-node\n" in
                    if kind="dom-op" && String.starts_with ~prefix payload then
                      Queue.push (String.sub payload (String.length prefix)
                        (String.length payload-String.length prefix)) requests);
                  let ids () = Lui_store.preorder store in
                  let rect id = W.Rects.get (A.rects surface) id in
                  let has_class id value =
                    match Lui_store.string_prop store id "style-class" with
                    | None -> false
                    | Some classes ->
                        List.mem value (String.split_on_char ' ' classes)
                  in
                  let anchor_id =
                    List.find
                      (fun id ->
                        Lui_store.string_prop store id
                          "accessibility-identifier"
                        = Some "native-date-scroll-anchor")
                      (ids ())
                  in
                  let anchor =
                    Ui_dom_native.el_of
                      (Native_embed.ext_snapshot (Lui_app.runtime app) anchor_id)
                  in
                  (Runtime.app_flush := fun () -> ignore (Lui_app.flush app));
                  Views_head.filter_value_phase (Option.get !instance) ~anchor
                    (Views_table.created_column ());
                  Host.drain ();
                  ignore (Lui_app.flush app);
                  ignore (A.store_changed surface);
                  ignore (A.repaint surface);
                  let menu =
                    List.find
                      (fun id -> Lui_store.kind store id = "popover")
                      (ids ())
                  and results =
                    List.find
                      (fun id -> has_class id "cp__select-results")
                      (ids ())
                  in
                  let last =
                    List.find
                      (fun id ->
                        Lui_store.kind store id = "list-item"
                        && List.exists
                             (fun child ->
                               Lui_store.string_prop store child "text"
                               = Some
                                   (List.assoc "custom-date"
                                      (I18n.timestamp_options ())))
                             (Lui_store.preorder ~root:id store))
                      (ids ())
                  in
                  check "The date menu fixture must reproduce nested overflow"
                    (W.Ui.scroll_cap ui menu > 0.
                    && W.Ui.scroll_cap ui results > 0.);
                  check "The final date option must begin clipped by the popup"
                    ((rect last).y +. (rect last).h
                    > (rect menu).y +. (rect menu).h);
                  let first =
                    List.find
                      (fun id -> Lui_store.kind store id = "list-item")
                      (ids ())
                  in
                  let point = rect first in
                  ignore
                    (A.handle surface
                       (W.Input.Move
                          ( (point.x +. (point.w /. 2.)) /. scale,
                            (point.y +. (point.h /. 2.)) /. scale )));
                  ignore (A.handle surface (W.Input.Wheel (0., -35.)));
                  ignore (A.repaint surface);
                  Printf.printf
                    "native date popup scale=%g inner=%.1f/%.1f outer=%.1f/%.1f\n\
                     %!"
                    scale
                    (W.Ui.scroll_offset ui results)
                    (W.Ui.scroll_cap ui results)
                    (W.Ui.scroll_offset ui menu)
                    (W.Ui.scroll_cap ui menu);
                  check
                    "A single wheel must exhaust the small inner date-list \
                     range"
                    (W.Ui.scroll_offset ui results = W.Ui.scroll_cap ui results);
                  check
                    "A single wheel must pass remaining distance into the date \
                     popup"
                    (W.Ui.scroll_offset ui menu = W.Ui.scroll_cap ui menu);
                  let r = rect last and viewport = rect menu in
                  check "One wheel must reveal the complete final date option"
                    (r.y >= viewport.y && r.y +. r.h <= viewport.y +. viewport.h);
                  let x = (r.x +. (r.w /. 2.)) /. scale
                  and y = (r.y +. (r.h /. 2.)) /. scale in
                  check "The revealed date option must be hit-testable"
                    (List.mem last
                       (W.hit_path store (A.rects surface) ~x:(x *. scale)
                          ~y:(y *. scale)));
                  let apply actions =
                    List.iter
                      (function
                        | W.Dispatch event ->
                            ignore (Lui_app.dispatch_event app event)
                        | _ -> ())
                      actions;
                    ignore (Lui_app.flush app);
                    ignore (A.store_changed surface);
                    ignore (A.repaint surface)
                  in
                  let option_rect=rect (List.find (fun id ->
                    Lui_store.string_prop store id "accessibility-identifier"=Some
                      (Printf.sprintf "ac-content-%d-6" !Views_popup.next_id)) (ids ())) in
                  apply (A.handle surface (W.Input.Move (x, y)));
                  apply
                    (A.handle surface
                       (W.Input.Button_down
                          (x, y, W.Input.Left, 1, W.Input.mods_none)));
                  apply
                    (A.handle surface
                       (W.Input.Button_up (x, y, W.Input.Left, W.Input.mods_none)));
                  check "The picker must keep its option mounted until measurement completes"
                    (not (Queue.is_empty requests) && not (List.exists
                      (fun id -> has_class id "ls-view-date-picker") (ids ())));
                  Queue.iter (Host_requests.dom_op env "measure-node") requests;
                  Host.drain ();ignore (Lui_app.flush app);
                  ignore (A.store_changed surface);ignore (A.repaint surface);
                  check
                    "Clicking the scrolled final date option must open the \
                     calendar"
                    (List.exists
                       (fun id -> has_class id "ls-view-date-picker")
                       (ids ()));
                  let popup=List.find (fun id -> has_class id "ls-view-date-picker") (ids ()) in
                  let first_day=List.find_map (fun id ->
                    match Lui_store.string_prop store id "accessibility-identifier" with
                    | Some name when String.starts_with ~prefix:"calendar-day-" name -> Some name
                    | _ -> None) (Lui_store.preorder ~root:popup store) in
                  check "Native filter calendars inherit the graph's Monday start"
                    (match first_day with
                     | Some name -> (match String.split_on_char '-' name with
                         | [_;_;year;month;day] ->
                             (Dates.fields (Dates.make ~year:(int_of_string year)
                               ~month:(int_of_string month) ~day:(int_of_string day) ())).wday=1
                         | _ -> false)
                     | None -> false);
                  check "A scrolled option passes its painted logical rectangle to the calendar"
                    (match Option.bind (Lui_store.string_prop store popup "anchor-rect")
                      Lui_protocol.anchor_rect_of_string with
                     | Some (x,y,w,h) ->
                         abs_float (x -. option_rect.x /. scale)<0.01
                         && abs_float (y -. option_rect.y /. scale)<0.01
                         && abs_float (w -. option_rect.w /. scale)<0.01
                         && abs_float (h -. option_rect.h /. scale)<0.01
                     | None -> false)))
            [ 1.; 2. ]);
      print_endline "native date popup nested scroll and final-option input: OK")

let () =
  List.iter (fun (mode, name, secondary, link) ->
    let snapshot = Ui_theme.snapshot mode in
    let install vars = Theme_vars.install_snapshot (Yojson.Safe.to_string (`Assoc
      ["mode",`String name;"vars",`Assoc (List.map (fun (k,v) -> k,`String v) vars)])) in
    install snapshot.vars;
    Theme_vars.set_dark (mode=Ui_theme.Dark);
    let palette = Ui_theme.css_palette mode ~accent:"logseq" in
    List.iter (fun (key, _) ->
      if String.starts_with ~prefix:"--ls-" key && String.ends_with ~suffix:"-color" key then
        check ("Native palette must honor CSS fallback substitution: " ^ name ^ "/" ^ key)
          (Option.is_some (Theme_vars.color_of ("var(" ^ key ^ ", #010203)"))))
      (palette.root @ palette.body);
    check ("Native secondary foreground differs from classic stylesheet: "^name)
      (Theme_vars.color_of "var(--ls-secondary-text-color)"=Some secondary);
    check ("Native link color differs from classic stylesheet: "^name)
      (Theme_vars.color_of "var(--ls-link-text-color)"=Some link);
    install (snapshot.vars @ ["--ls-secondary-text-color","#010203"]);
    check "Explicit theme snapshot colors must override the classic palette"
      (Theme_vars.color_of "var(--ls-secondary-text-color)"=Some (Lui_scene.color 1 2 3 255)))
    [Ui_theme.Light,"light",Lui_scene.color 22 30 46 255,Lui_scene.color 16 107 163 255;
     Ui_theme.Dark,"dark",Lui_scene.color 223 223 223 255,Lui_scene.color 138 187 187 255];
  let snapshot = Ui_theme.snapshot Ui_theme.Light in
  Theme_vars.install_snapshot (Yojson.Safe.to_string (`Assoc
    ["mode",`String "light";"vars",`Assoc (List.map (fun (k,v) -> k,`String v) snapshot.vars)]));
  Theme_vars.set_dark false;
  print_endline "native complete classic palette: OK"

let () = with_test_entry (fun () ->
  let module A = Lui_window.Assembly in
  let module W = Lui_window in
  let failures = ref [] in
  let expect message condition = if not condition then failures:=message::!failures in
  let previous_worker = !Runtime.worker and previous_model = !Runtime.read_model
  and previous_flush = !Runtime.app_flush
  and previous_dialog = !Properties_dialog.current
  and previous_signal = !Properties_dialog.current_sig
  and previous_ops = !Views_state.ops_ref in
  let rows = ["row-a";"row-b"] in
  let view_uuid = "property-fixture-view" in
  let full_resource = ref None in
  let map fields = Wire.Map (List.map (fun (key,value) -> Wire.Keyword key,value) fields) in
  let block uuid = map ["block/uuid",Wire.Uuid uuid;"block/title",Wire.String uuid;
    "db/id",Wire.Int (if uuid="row-a" then 123 else 124)] in
  let metadata_request uuid = map ["id",Wire.Uuid uuid;"opts",map
    ["block-metadata?",Wire.Bool true;"children?",Wire.Bool false;
     "include-property-block?",Wire.Bool false]] in
  let render_request = Wire.Map [Wire.String "id",Wire.Uuid "row-a";
    Wire.String "opts",map ["render-data?",Wire.Bool true]] in
  let properties = List.init 30 (fun index -> Wire.Map
    [Wire.Keyword "db/ident",Wire.Keyword ("test/property-"^string_of_int index);
     Wire.Keyword "block/title",Wire.String (Printf.sprintf "Property %02d" index);
     Wire.Keyword "logseq.property/type",Wire.Keyword "number"]) in
  Views_view.install_ops ();
  Runtime.worker:=Some {Worker_client.invoke_fn=(fun name args ->
    Js.Promise.resolve (match name,args with
      | "thread-api/get-all-properties",_ -> Wire.List properties
      | "thread-api/entity",[_;Wire.List [Wire.Keyword "block/uuid";Wire.Uuid uuid]]
        when List.mem uuid rows -> block uuid
      | "thread-api/entity",[_;Wire.List [Wire.Keyword "db/ident";Wire.Keyword ident]] ->
          List.find (fun property -> Wire.get property "db/ident" = Some (Wire.Keyword ident)) properties
      | "thread-api/get-property-values",_ -> Wire.List []
      | "thread-api/get-render-snapshots",[Wire.String "property-fixture";request]
        when request=map ["blocks",Wire.Array [];"children",Wire.Array [];
          "resources",Wire.Array [Option.get !full_resource]] ->
          map ["slots",Wire.Map [Wire.Array [Wire.Keyword "resource";Option.get !full_resource],
            map ["value",map ["partition",Wire.Keyword "flat";
              "rows",Wire.Array (List.map (fun uuid -> Wire.Uuid uuid) rows);
              "count",Wire.Int 2]]]]
      | "thread-api/get-blocks",[Wire.String "property-fixture";Wire.Array requests]
        when requests=List.map metadata_request rows ->
          Wire.Array (List.map (fun uuid -> map ["id",Wire.Uuid uuid;"block",block uuid]) rows)
      | "thread-api/get-blocks",[Wire.String "property-fixture";Wire.Array [request]]
        when request=render_request -> Wire.Array [map ["id",Wire.Uuid "row-a";"block",block "row-a"]]
      | _ -> failwith ("Unexpected property fixture request: "^name)));
    on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
  Runtime.read_model:=(fun () -> {Model.initial with repo=Some "property-fixture"});
  Fun.protect ~finally:(fun () ->
    Runtime.worker:=previous_worker;Runtime.read_model:=previous_model;
    Runtime.app_flush:=previous_flush;Properties_dialog.current:=previous_dialog;
    Properties_dialog.current_sig:=previous_signal;Views_state.ops_ref:=previous_ops) (fun () ->
    List.iter (fun scale ->
      Properties_dialog.current:=None;Properties_dialog.current_sig:=None;
      let inst_cell = ref None in
      let surface = A.create ~layout:(module Lui_layout) ~scale_cell:(ref scale)
        ~text:{measure=(fun _ _ -> 80.*.scale,20.*.scale);
          text_ops=(fun _ _ _ _ -> []);hit_text=(fun _ _ ~lx:_ ~ly:_ ~lw:_ ~lh:_ -> 0);
          caret_ops=(fun _ _ ~lw:_ ~lh:_ ->
            {W.Ui.c_before=Fun.id;c_after=Fun.id;c_up=Fun.id;c_down=Fun.id;
             c_rect=(fun _ -> 0.,0.,20.*.scale)})}
        ~renderer:{Lui_host.name="property-picker-test";render=(fun _ -> Bytes.empty)}
        ~width:(int_of_float (1440.*.scale)) ~height:(int_of_float (932.*.scale)) () in
      Lui_host.set_reduced_motion (A.host surface) true;
      let app = Lui_app.create (A.backend surface (profile MacOS GenericHost)) ()
        (fun () () -> ()) (fun context _ _ ->
          let inst = Views_state.make ~sched:context.Lui_ui.ui_scheduler
            ~kind:Views_state.KAllPages ~feature:"all-pages" ~owner:Wire.Nil in
          let state = {(Views_state.empty_vstate ()) with
            Views_state.selected=Views_state.Sset.of_list rows;view_uuid;
            data=Views_wire.VFlat {rows;count=2;previews=Hashtbl.create 0;qprops=[]}} in
          let inst = {inst with Views_state.st=Signal.state context.Lui_ui.ui_scheduler state} in
          let full_context = match Views_state.ctx_of inst with
            | Wire.Map fields -> Wire.Map (List.filter
                (fun (key,_) -> key<>Wire.kw "initial-row-count") fields)
            | _ -> failwith "Invalid property fixture context" in
          full_resource:=Some (Views_db.key_view_data view_uuid full_context);
          inst_cell:=Some inst;
          Lui_elements.column ~grow:1.
            [Lui_elements.box ~height:96 [];Views_table.action_bar inst;
             Properties_area.new_property_btn
               {Properties_value.owner_key="property-fixture";jump_owner=Jump_state.owner ~scope:"main" ~container:("property-fixture");block_uuid="row-a";block_id=Some 123;refresh=(fun () -> ());
                is_page=true;class_schema=false} ~for_class:false ~owner_title:"Page fixture";
             Properties_dialog.view]) in
      Runtime.app_flush:=(fun () -> ignore (Lui_app.flush app));
      Fun.protect ~finally:(fun () -> Properties_dialog.close ();ignore (Lui_app.dispose app)) (fun () ->
        ignore (Lui_app.start app);
        let store = A.store surface in
        let refresh () = ignore (Lui_app.flush app);ignore (A.store_changed surface);ignore (A.repaint surface) in
        let apply actions = List.iter (function W.Dispatch event -> ignore (Lui_app.dispatch_event app event) | _ -> ()) actions;refresh () in
        refresh ();
        let ids () = Lui_store.preorder store in
        let rect id = W.Rects.get (A.rects surface) id in
        let click id =
          let r = rect id in
          let x,y = (r.x+.r.w/.2.)/.scale,(r.y+.r.h/.2.)/.scale in
          apply (A.handle surface (W.Input.Button_down (x,y,W.Input.Left,1,W.Input.mods_none)));
          apply (A.handle surface (W.Input.Button_up (x,y,W.Input.Left,W.Input.mods_none))) in
        let inline_trigger = List.find (fun id -> Lui_store.kind store id="button"
          && Lui_store.string_prop store id "text"=Some (I18n.t "property/add-new")) (ids ()) in
        expect "Inline Add property differs from the 28-point reference height"
          (abs_float ((rect inline_trigger).h-.28.*.scale)<0.1);
        let install mode overrides =
          let snapshot = Ui_theme.snapshot mode in
          let vars = List.fold_left (fun vars (key,value) -> (key,value)::List.remove_assoc key vars)
            snapshot.Ui_theme.vars overrides in
          Theme_vars.install_snapshot (Yojson.Safe.to_string (`Assoc
            ["mode",`String (match mode with Ui_theme.Light -> "light" | Dark -> "dark");
             "vars",`Assoc (List.map (fun (key,value) -> key,`String value) vars)]));
          Theme_vars.set_dark (mode=Ui_theme.Dark) in
        List.iter (fun (mode,overrides) ->
          install mode overrides;
          List.iter (fun hovered ->
            let colors = ref [] in
            let scene = Lui_scene.create
              ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:1 ~h:1)
              ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:1 ~h:1) in
            Lui_paint.paint {Lui_paint.default_hooks with
              layout=(fun id -> Lui_paint.placement_of_rect (rect id));
              color_of=Theme_vars.color_of;shadow_of=Lui_paint.parse_shadows Theme_vars.color_of;
              state_of=(fun id -> if id=inline_trigger then {Lui_paint.state_neutral with hovered}
                else Lui_paint.state_neutral);
              text_ops=(fun id _ color _ -> colors:=(id,color)::!colors;[])}
              store scene ~width:(int_of_float (1440.*.scale)) ~height:(int_of_float (932.*.scale))
              ~scale ~clear:(Lui_scene.color 0 0 0 0);
            let expected = if hovered then "hsl(var(--secondary))" else "hsl(var(--secondary) / 0.7)" in
            expect "Inline Add property does not follow the master secondary background in this theme/state"
              (List.exists (function Lui_scene.Fill f -> f.frect=rect inline_trigger
                && Some f.fcolor=Theme_vars.color_of expected | _ -> false) scene.ops);
            expect "Inline Add property does not follow the master secondary foreground in this theme"
              (List.exists (fun (id,color) -> id=inline_trigger
                && Some color=Theme_vars.color_of "hsl(var(--secondary-foreground))") !colors)) [false;true])
          [Ui_theme.Light,[];Dark,[];
           Light,["--secondary","120 50% 80%";"--secondary-foreground","120 60% 10%"]];
        install Ui_theme.Light [];
        click inline_trigger;
        let inline_popup = List.find_opt (fun id -> Lui_store.kind store id="popover") (ids ()) in
        expect "Inline Add property does not open a popover" (Option.is_some inline_popup);
        Option.iter (fun popup ->
          let button_rect = rect inline_trigger and popup_rect = rect popup in
          expect "Inline Add property opens away from its trigger"
            (abs_float (popup_rect.x-.button_rect.x)<0.1
             && abs_float (popup_rect.y-.button_rect.y-.button_rect.h)<0.1)) inline_popup;
        click inline_trigger;
        expect "A second inline Add property press does not close the popup" (not (Properties_dialog.is_open ()));
        let trigger = List.find (fun id -> Lui_store.kind store id="button"
          && Lui_store.string_prop store id "accessibility-label"=Some (I18n.t "property/set-property")) (ids ()) in
        click trigger;
        let popup = List.find_opt (fun id -> Lui_store.kind store id="popover") (ids ()) in
        expect "Bulk property selection must open an anchored popover" (Option.is_some popup);
        Option.iter (fun popup ->
          let field = List.find (fun id -> Lui_store.kind store id="text-field") (ids ()) in
          let row = List.find (fun id -> Lui_store.kind store id="list-item") (ids ()) in
          let title = List.find (fun id -> Lui_store.kind store id="text"
            && Lui_store.string_prop store id "text"=Some "Property 00") (ids ()) in
          let colors = ref [] in
          let paint_scene = Lui_scene.create
            ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:1 ~h:1)
            ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:1 ~h:1) in
          Lui_paint.paint {Lui_paint.default_hooks with
            layout=(fun id -> Lui_paint.placement_of_rect (rect id));
            color_of=Theme_vars.color_of;shadow_of=Lui_paint.parse_shadows Theme_vars.color_of;
            state_of=(fun id -> if id=field then {Lui_paint.state_neutral with focused=true; focus_visible=true}
              else W.Ui.state_of (A.ui surface) store id);
            text_ops=(fun id _ color _ -> colors:=(id,color)::!colors;[])}
            store paint_scene ~width:(int_of_float (1440.*.scale))
            ~height:(int_of_float (932.*.scale)) ~scale ~clear:(Lui_scene.color 0 0 0 0);
          expect "Property selection paints an accent instead of the neutral reference fill"
            (List.exists (function Lui_scene.Fill f -> f.frect=rect row
              && Some f.fcolor=Theme_vars.color_of "var(--lx-gray-04)" | _ -> false) paint_scene.ops);
          expect "Highlighted property titles do not use the reference secondary foreground"
            (List.exists (fun (id,color) -> id=title
              && Some color=Theme_vars.color_of "var(--ls-secondary-text-color)") !colors);
          let input = rect field in
          let focus_rect = Lui_scene.rect (input.x-.3.*.scale) (input.y-.3.*.scale)
            (input.w+.6.*.scale) (input.h+.6.*.scale) in
          expect "The compact property input paints an unwanted focus ring"
            (not (List.exists (function Lui_scene.Fill f -> f.frect=focus_rect | _ -> false) paint_scene.ops));
          expect "The property popup lacks its rounded, bordered background"
            (List.exists (function Lui_scene.Fill f ->
              f.frect=rect popup && f.fborder=(scale,scale,scale,scale)
              && Some f.fcolor=Theme_vars.color_of "hsl(var(--popover))"
              && let a,b,c,d=f.fradii in List.for_all (fun r -> abs_float (abs_float r-.6.*.scale)<0.1) [a;b;c;d]
              | _ -> false) paint_scene.ops);
          let row_ids () = List.filter (fun id -> Lui_store.kind store id="list-item") (ids ()) in
          let original_rows = row_ids () in
          let selected_keys () = row_ids () |> List.filter (fun id ->
              Lui_store.string_prop store id "background"=
                Some "var(--lx-gray-04, var(--ls-menu-hover-color, hsl(var(--secondary))))")
            |> List.filter_map (fun row -> List.find_map (fun id ->
                if Lui_query.is_desc store id row && Lui_store.kind store id="text" then
                  Lui_store.string_prop store id "text"
                else None) (ids ())) in
          let key key mods = apply (A.handle surface (W.Input.Key_down (key,mods,false))) in
          key W.Input.Arrow_up W.Input.mods_none;
          expect "Previous does not wrap to the final property" (selected_keys ()=["Property 29"]);
          expect "Property navigation moves focus out of the input" (W.Ui.focused (A.ui surface)=field);
          let results = List.find (fun id -> Lui_store.kind store id="list") (ids ()) in
          let final_row = List.hd (List.rev (row_ids ())) in
          let viewport = rect results and selected_row = rect final_row in
          expect "Keyboard selection remains clipped below the property viewport"
            (selected_row.y>=viewport.y && selected_row.y+.selected_row.h<=viewport.y+.viewport.h+.0.1);
          key W.Input.Arrow_down W.Input.mods_none;
          expect "Next does not wrap to the first property" (selected_keys ()=["Property 00"]);
          key W.Input.Arrow_down {W.Input.mods_none with shift=true};
          expect "Modified arrows unexpectedly change property selection" (selected_keys ()=["Property 00"]);
          expect "Property navigation remounts the input or its rows"
            (row_ids ()=original_rows && List.mem field (ids ()));
          List.iter (fun (width,height) ->
            Lui_host.resize (A.host surface) ~width:(int_of_float (width*.scale))
              ~height:(int_of_float (height*.scale)) ~scale;refresh ();
            let p = rect popup and t = rect trigger in
            expect "A property picker loses its trigger's leading edge" (abs_float (p.x-.t.x)<1.*.scale);
            expect "A property picker moves over its trigger instead of fitting below"
              (abs_float (p.y-.t.y-.t.h)<1.*.scale);
            expect "A property picker escapes its resized viewport"
              (p.y+.p.h<= (height-.8.)*.scale+.0.1);
            expect "A property picker differs from the reference width" (abs_float (p.w-.226.*.scale)<1.);
            expect "A property picker exceeds its normal results height" (p.h<=288.*.scale+.0.1))
            [1440.,932.;1140.,329.;800.,260.;1440.,932.];
          let selected = Option.get !Properties_dialog.current in
          expect "The property picker loses bulk selection targets"
            (selected.Properties_dialog.d_target.uuids=["row-a";"row-b"]);
          let results = List.find (fun id -> Lui_store.kind store id="list") (ids ()) in
          Lui_host.resize (A.host surface) ~width:(int_of_float (1140.*.scale))
            ~height:(int_of_float (329.*.scale)) ~scale;refresh ();
          let p = rect popup in
          apply (A.handle surface (W.Input.Move ((p.x+.10.*.scale)/.scale,(p.y+.p.h-.10.*.scale)/.scale)));
          apply (A.handle surface (W.Input.Wheel (0.,-2000.)));
          apply (A.handle surface (W.Input.Wheel (0.,-2000.)));
          expect "A property list at its end swallows scrolling needed by its outer popup"
            (W.Ui.scroll_offset (A.ui surface) popup > 0.);
          let last = List.hd (List.rev (List.filter (fun id -> Lui_store.kind store id="list-item") (ids ()))) in
          let last_rect = rect last and p = rect popup in
          expect "The final property remains clipped in a short window"
            (last_rect.y>=p.y && last_rect.y+.last_rect.h<=p.y+.p.h+.0.1);
          Lui_host.resize (A.host surface) ~width:(int_of_float (1440.*.scale))
            ~height:(int_of_float (932.*.scale)) ~scale;refresh ();
          let r = rect results in
          apply (A.handle surface (W.Input.Move ((r.x+.10.*.scale)/.scale,(r.y+.10.*.scale)/.scale)));
          apply (A.handle surface (W.Input.Wheel (0.,-2000.)));
          expect "A bounded property list cannot scroll to its final rows"
            (W.Ui.scroll_offset (A.ui surface) results > 0.);
          click field;
          apply (A.handle surface (W.Input.Text_input "Property 29"));
          expect "Property filtering does not reduce the visible list"
            (List.length (List.filter (fun id -> Lui_store.kind store id="list-item") (ids ()))=1);
          apply (A.handle surface (W.Input.Key_down (W.Input.Return,W.Input.mods_none,false)));
          expect "Enter does not advance the chosen property to value editing"
            (match (Option.get !Properties_dialog.current).Properties_dialog.d_phase with
             | Properties_dialog.Value_edit prop -> Properties_dialog.ident_of prop="test/property-29"
             | _ -> false);
          apply (A.handle surface (W.Input.Key_down (W.Input.Escape,W.Input.mods_none,false)));
          expect "Escape does not dismiss the property picker" (not (Properties_dialog.is_open ()));
          let unset = List.find (fun id -> Lui_store.kind store id="button"
            && Lui_store.string_prop store id "accessibility-label"=Some (I18n.t "property/unset-property")) (ids ()) in
          click unset;
          expect "Unset property does not preserve its operation and selected targets"
            (match !Properties_dialog.current with
             | Some d -> d.Properties_dialog.d_remove && d.d_target.uuids=["row-a";"row-b"]
             | None -> false);
          apply (A.handle surface (W.Input.Key_down (W.Input.Escape,W.Input.mods_none,false)));
          expect "Escape does not dismiss the unset picker" (not (Properties_dialog.is_open ()));
          click trigger;
          apply (A.handle surface (W.Input.Text_input "Fresh type fixture"));
          key W.Input.Return W.Input.mods_none;
          let type_control = List.find_opt (fun id -> Lui_store.kind store id="select") (ids ()) in
          expect "New property type selection is missing its control" (Option.is_some type_control);
          Option.iter (fun control ->
            let menu () = List.find_opt (fun id -> Lui_store.kind store id="dropdown-menu") (ids ()) in
            expect "The type menu does not open automatically" (Option.is_some (menu ()));
            let first = List.find (fun id -> Lui_store.kind store id="menu-item"
              && Lui_store.string_prop store id "text"=Some (I18n.t "property/type-text")) (ids ()) in
            expect "The type control has no keyboard focus on entry" (W.Ui.focused (A.ui surface)=control);
            expect "The first type is not highlighted on entry" (W.Ui.hl_item (A.ui surface)=first);
            let type_popup = List.find (fun id -> Lui_store.kind store id="popover") (ids ()) in
            let p = rect type_popup and c = rect control in
            expect "Type selection retains the tall property results popup" (abs_float (p.h-.34.*.scale)<0.1);
            expect "The type control is not aligned with the property name" (abs_float (c.y-.p.y-.scale)<0.1);
            expect "The type control differs from the 32-point reference height" (abs_float (c.h-.32.*.scale)<0.1);
            key W.Input.Arrow_down W.Input.mods_none;
            expect "Type menu does not navigate to Number"
              (Lui_store.string_prop store (W.Ui.hl_item (A.ui surface)) "text"=Some (I18n.t "property/type-number"));
            key W.Input.Escape W.Input.mods_none;
            expect "Inner Escape closes the entire property workflow"
              (Properties_dialog.is_open () && menu ()=None);
            expect "Inner Escape fails to restore type-control focus" (W.Ui.focused (A.ui surface)=control);
            key W.Input.Arrow_up W.Input.mods_none;
            expect "The type selector cannot reopen with the keyboard" (Option.is_some (menu ()));
            expect "ArrowUp does not focus the final type"
              (Lui_store.string_prop store (W.Ui.hl_item (A.ui surface)) "text"=Some (I18n.t "property/type-asset"));
            key W.Input.Escape W.Input.mods_none;
            key W.Input.Escape W.Input.mods_none;
            expect "Outer Escape leaves the property workflow open" (not (Properties_dialog.is_open ()))) type_control;
          Properties_dialog.close ();refresh ();
          click trigger;
          apply (A.handle surface (W.Input.Key_down (W.Input.Arrow_down,W.Input.mods_none,false)));
          apply (A.handle surface (W.Input.Key_down (W.Input.Return,W.Input.mods_none,false)));
          expect "Enter ignores the property selected with the keyboard"
            (match (Option.get !Properties_dialog.current).Properties_dialog.d_phase with
             | Properties_dialog.Value_edit prop -> Properties_dialog.ident_of prop="test/property-1"
             | _ -> false);
          apply (A.handle surface (W.Input.Key_down (W.Input.Escape,W.Input.mods_none,false)));
          click trigger;
          Views_state.update (Option.get !inst_cell)
            (fun state -> {state with Views_state.selected=Views_state.Sset.empty});refresh ();
          Host.drain (); refresh ();
          expect "Removing a property trigger leaves a detached active workflow"
            (not (Properties_dialog.is_open ()))) popup)
      ) [1.;2.]);
  List.iter prerr_endline (List.rev !failures);
  check "Native bulk property picker anchoring and viewport bounds" (!failures=[]);
  print_endline "native bulk property picker anchoring and viewport bounds: OK")


let () = with_test_entry (fun () ->
  let module A = Lui_window.Assembly in
  let module W = Lui_window in
  let previous_flush = !Runtime.app_flush in
  Fun.protect ~finally:(fun () -> Runtime.app_flush:=previous_flush) (fun () ->
    List.iter (fun scale ->
      List.iter (fun (label,titles,query,expected,choice) ->
        let chosen = ref None in
        let surface = A.create ~layout:(module Lui_layout) ~scale_cell:(ref scale)
          ~text:{measure=(fun _ _ -> 80.*.scale,20.*.scale);
            text_ops=(fun _ _ _ _ -> []);hit_text=(fun _ _ ~lx:_ ~ly:_ ~lw:_ ~lh:_ -> 0);
            caret_ops=(fun _ _ ~lw:_ ~lh:_ ->
              {W.Ui.c_before=Fun.id;c_after=Fun.id;c_up=Fun.id;c_down=Fun.id;
               c_rect=(fun _ -> 0.,0.,20.*.scale)})}
          ~renderer:{Lui_host.name="property-ranking-test";render=(fun _ -> Bytes.empty)}
          ~width:(int_of_float (400.*.scale)) ~height:(int_of_float (600.*.scale)) () in
        let app = Lui_app.create (A.backend surface (profile MacOS GenericHost)) ()
          (fun () () -> ()) (fun _ _ _ ->
            Properties_select.view ~placeholder:"Rank fixture" ~compact:true ~new_case_sensitive:true
              ~new_option:(fun value -> chosen:=Some ("new:"^value))
              (List.map (fun title -> Properties_select.item title (fun () -> chosen:=Some title)) titles)) in
        Runtime.app_flush:=(fun () -> ignore (Lui_app.flush app));
        Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
          ignore (Lui_app.start app);
          let refresh () = ignore (Lui_app.flush app);ignore (A.store_changed surface);ignore (A.repaint surface) in
          let apply actions = List.iter (function W.Dispatch event -> ignore (Lui_app.dispatch_event app event) | _ -> ()) actions;refresh () in
          refresh ();
          let field = W.Ui.focused (A.ui surface) in
          apply (A.handle surface (W.Input.Text_input query));
          let store = A.store surface in
          let keys = Lui_store.preorder store |> List.filter (fun id -> Lui_store.kind store id="list-item")
            |> List.filter_map (fun id -> Lui_store.string_prop store id "key") in
          check ("Native property ranking: "^label) (keys=expected);
          check ("Native ranked input keeps focus: "^label) (W.Ui.focused (A.ui surface)=field && field<>0);
          apply (A.handle surface (W.Input.Key_down (W.Input.Return,W.Input.mods_none,false)));
          check ("Native ranked Enter: "^label) (!chosen=Some choice)))
        ["sparse match",["User Avatar";"Status";"Tags"],"Sta",["Status";"__new__";"User Avatar"],"Status";
         "new before sparse-only matches",["User Avatar"],"Sta",["__new__";"User Avatar"],"new:Sta";
         "case-sensitive property creation",["Status"],"status",["Status";"__new__"],"Status";
         "Unicode accent",[{js|Café|js};"Cafe menu"],"cafe",[{js|Café|js};"__new__";"Cafe menu"],{js|Café|js};
         "Unicode sparse match",[{js|中文|js};{js|中间文字|js}],{js|中文|js},[{js|中文|js};{js|中间文字|js}],{js|中文|js}]) [1.;2.]);
  print_endline "native property ranking and submission: OK")

let () =
  let previous_env = !Host_requests.env in
  let rects = Lui_window.Rects.create () in
  let repaint_count = ref 0 in
  let env : Host_requests.env = {
    store = Lui_store.create (); ui = Lui_window.Ui.create (); rects;
    rect_of = Lui_window.Rects.get rects; scale = (fun () -> 1.);
    measure = (fun _ _ -> failwith "Unexpected theme measurement");
    image_size_of = (fun _ -> None);
    text_flow=(fun _ -> None);text_layout = (fun _ _ -> failwith "Unexpected theme text layout");
    apply_batch = (fun _ -> failwith "Unexpected theme batch");
    apply_actions = (fun _ -> failwith "Unexpected theme input");
    set_ime_rect = (fun _ -> failwith "Unexpected theme IME update");
    focused_text_input = (fun _ -> failwith "Unexpected theme focus");
    toggle_native_performance = (fun () -> failwith "Unexpected native performance toggle");
    repaint = (fun () -> incr repaint_count);
  } in
  let state mode accent = Host_requests.handle ("ui-state\n" ^
    Yojson.Safe.to_string (`Assoc ["data", `Assoc
      ["theme", `String mode; "color", `String accent]])) in
  Fun.protect ~finally:(fun () ->
      state "light" "logseq"; Host_requests.env := previous_env) (fun () ->
    Host_requests.env := Some env;
    List.iter (fun (mode, name) ->
      let snapshot = Ui_theme.snapshot mode in
      Host_requests.handle ("theme-snapshot\n" ^ Yojson.Safe.to_string (`Assoc
        ["mode", `String name; "vars", `Assoc
          (List.map (fun (key,value) -> key,`String value) snapshot.vars)]));
      state name "orange";
      check ("Native appearance must deliver the orange accent in " ^ name)
        (Theme_vars.color_of "hsl(var(--primary))"
         = Lui_window.Theme.color_of "hsl(24, 94%, 50%)");
      if mode = Ui_theme.Light then
        check "Inherited bullet color must resolve before body overrides its gray family"
          (Theme_vars.color_of "var(--ls-block-bullet-color)"
           = Some (Lui_scene.color 199 199 199 255));
      let orange = Theme_vars.color_of "var(--ls-primary-text-color)" in
      state name "blue";
      check ("Native appearance must update primary channels in " ^ name)
        (Theme_vars.color_of "hsl(var(--primary))"
         = Lui_window.Theme.color_of "hsl(206, 100%, 50%)");
      check ("Native appearance must change the neutral family in " ^ name)
        (Theme_vars.color_of "var(--ls-primary-text-color)" <> orange);
      check "Native appearance requests must repaint" (!repaint_count > 0))
      [Ui_theme.Light,"light";Ui_theme.Dark,"dark"];
    let previous_repaints = !repaint_count in
    Host_requests.handle ("ui-state\n" ^ Yojson.Safe.to_string (`Assoc
      ["data", `Assoc ["theme", `String "dark"; "color", `String "blue";
                        "font", `String "mono"]]));
    check "Non-palette document state still schedules native redraw"
      (!repaint_count > previous_repaints));
  print_endline "native dataset mode and accent delivery: OK"

let () = Option.iter (fun reference_file ->
  let open Yojson.Safe.Util in
  let cases = Yojson.Safe.from_file reference_file |> to_list in
  let failures = ref [] and count = ref 0 in
  List.iter (fun case ->
      let mode_name = case |> member "mode" |> to_string in
      let mode = Ui_theme.mode_of_string mode_name in
      let accent = case |> member "accent" |> to_string in
      let snapshot = Ui_theme.snapshot mode in
      Theme_vars.install_snapshot (Yojson.Safe.to_string (`Assoc
        ["mode", `String mode_name; "vars", `Assoc
          (List.map (fun (name, value) -> name, `String value) snapshot.vars)]));
      Theme_vars.set_accent accent;
      Theme_vars.set_dark (mode = Ui_theme.Dark);
      case |> member "checks" |> to_list |> List.iter (fun item ->
        incr count;
        let expression = item |> member "expression" |> to_string in
        let expected = match item |> member "css" with
          | `Null -> None
          | value -> Lui_window.Theme.color_of (to_string value) in
        if Theme_vars.color_of expression <> expected then
          failures := (mode_name ^ "/" ^ accent ^ ": " ^ expression) :: !failures)) cases;
  List.iter prerr_endline (List.rev !failures);
  check "Native CSS variables must match the actual reference stylesheet" (!failures = []);
  Printf.printf "native reference palette: %d colors across %d variants: OK\n%!"
    !count (List.length cases)) (Sys.getenv_opt "LOGSEQ_NATIVE_THEME_REFERENCE")

let () = Option.iter (fun path ->
  check "Scene capture must include its exact paint context"
    (Sys.file_exists (path ^ ".context"));
  let (store,nodes,scale,mode,accent,vars,paint_generation,theme_generation,
       visible,dirty,paint_age :
      Lui_store.t * (int * Lui_paint.placement * Lui_paint.state * bool
        * int list option * Lui_paint.scroll_metrics option) list
      * float * Lui_theme.mode * string * (string * string) list * int * int
      * bool * bool * float) =
    In_channel.with_open_bin (path ^ ".context") Marshal.from_channel in
  let actual : Lui_scene.t = In_channel.with_open_bin path Marshal.from_channel in
  Printf.printf "native paint context: visible=%b dirty=%b age=%.3fs generation=%d/%d\n%!"
    visible dirty paint_age paint_generation theme_generation;
  check "Paint acceptance requires a visible window and a settled scene" (visible && not dirty);
  check "Captured paint must use the current theme generation"
    (paint_generation=theme_generation);
  let table = Theme_vars.vars_of_mode mode in
  Hashtbl.reset table;
  List.iter (fun (name,value) -> Hashtbl.replace table name value) vars;
  Theme_vars.mode := mode;
  Theme_vars.accent := accent;
  let contexts = Hashtbl.create (List.length nodes) in
  List.iter (fun (id,rect,state,hidden,mounted,scroll) ->
    Hashtbl.add contexts id (rect,state,hidden,mounted,scroll)) nodes;
  let lookup id = Hashtbl.find contexts id in
  let replay = Lui_scene.create
    ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:2048 ~h:2048)
    ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:1024 ~h:1024) in
  let text = Text_engine.create ~scene:(fun () -> replay)
    ~scale:(fun () -> scale) ~store:(fun () -> store) in
  Lui_paint.paint
    {icon_hooks with
     layout=(fun id -> let r,_,_,_,_ = lookup id in r);
     state_of=(fun id -> let _,state,_,_,_ = lookup id in state);
     hidden=(fun id -> let _,_,hidden,_,_ = lookup id in hidden);
     mounted_children=(fun id -> let _,_,_,mounted,_ = lookup id in mounted);
     scroll_of=(fun id -> let _,_,_,_,scroll = lookup id in scroll);
     text_ops=Text_engine.text_ops text}
    store replay ~width:actual.width ~height:actual.height ~scale
    ~clear:(Lui_scene.color 0 0 0 0);
  let has_class id name =
    match Lui_store.string_prop store id "style-class" with
    | None -> false | Some classes -> List.mem name (String.split_on_char ' ' classes) in
  let pane = List.find (fun (id,_,_,_,_,_) -> has_class id "panel-wrap") nodes in
  let pane_id,_,_,_,_,_ = pane in
  let controls = List.filter (fun (id,_,_,hidden,_,_) ->
    not hidden && Lui_query.is_desc store id pane_id
    && List.mem (Lui_store.kind store id) ["button";"link"]
    && Lui_store.string_prop store id "background" <> None) nodes in
  check "Replay must exercise the real Settings controls" (List.length controls >= 21);
  let matched = ref 0 in
  List.iter (fun (id,placement,_,_,_,_) ->
    let rect = placement.Lui_paint.p_rect in
    let fills scene = List.filter_map (function
      | Lui_scene.Fill fill when fill.frect=rect && fill.fcolor.a > 0
          && fill.fopacity > 0. -> Some (fill.fcolor,fill.fopacity)
      | _ -> None) scene.Lui_scene.ops in
    let expected = fills replay and received = fills actual in
    if expected <> [] then incr matched;
    List.iter (fun (color,opacity) ->
      check (Printf.sprintf "Captured control %d differs from direct paint" id)
        (List.exists (fun (actual_color,actual_opacity) ->
          color=actual_color && abs_float (opacity-.actual_opacity) < 0.01) received)) expected)
    controls;
  check "Replay must cover every nontransparent Settings control" (!matched >= 20);
  Printf.printf "native captured Settings paint: %d controls match direct replay\n%!"
    !matched) (Sys.getenv_opt "LOGSEQ_NATIVE_PAINT_REPLAY")

let () = with_test_entry (fun () ->
  let module A = Lui_window.Assembly in
  let module W = Lui_window in
  let previous_width = Host.inner_width () and previous_height = Host.inner_height ()
  and previous_flush = !Runtime.app_flush in
  Fun.protect ~finally:(fun () ->
    Host.set_window_size previous_width previous_height;
    Runtime.app_flush := previous_flush) (fun () ->
    List.iter (fun scale -> List.iter (fun (name, cap) ->
      Host.set_window_size 1440. 932.;
      let listener_count () = List.length
        (Option.value (Hashtbl.find_opt Platform.window_listeners "resize") ~default:[]) in
      let before = listener_count () in
      let surface = A.create ~layout:(module Lui_layout) ~scale_cell:(ref scale)
        ~text:{measure=(fun _ _ -> 80.*.scale,20.*.scale);text_ops=(fun _ _ _ _ -> []);
          hit_text=(fun _ _ ~lx:_ ~ly:_ ~lw:_ ~lh:_ -> 0);
          caret_ops=(fun _ _ ~lw:_ ~lh:_ ->
            {W.Ui.c_before=Fun.id;c_after=Fun.id;c_up=Fun.id;c_down=Fun.id;
             c_rect=(fun _ -> 0.,0.,20.*.scale)})}
        ~renderer:{Lui_host.name="shared-dialog-test";render=(fun _ -> Bytes.empty)}
        ~width:(int_of_float (1440.*.scale)) ~height:(int_of_float (932.*.scale)) () in
      let app = Lui_app.create (A.backend surface (profile MacOS GenericHost))
        Model.initial (fun m () -> m) (fun _ ms _ -> Dialogs_view.dialog_view name ms) in
      Runtime.app_flush := (fun () -> ignore (Lui_app.flush app));
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        ignore (Lui_app.start app);
        ignore (Lui_app.flush app);
        let store = A.store surface in
        let dialog = List.find (fun id -> Lui_store.kind store id="dialog") (Lui_store.preorder store) in
        List.iter (fun width ->
          Host.set_window_size width 932.;
          Platform.emit_event "resize" (Js.Json.JObject []);
          Lui_host.resize (A.host surface) ~width:(int_of_float (width*.scale))
            ~height:(int_of_float (932.*.scale)) ~scale;
          ignore (Lui_app.flush app);ignore (A.store_changed surface);ignore (A.repaint surface);
          let rect = W.Rects.get (A.rects surface) dialog in
          let cap = match cap with Some cap -> cap | None -> if width>=1024. then 768. else 672. in
          let expected = Float.min cap (width-.32.) in
          check (Printf.sprintf "%s short-content width at %.0f/%.0f: %.2f rather than %.2f"
            name width scale (rect.w/.scale) expected)
            (abs_float (rect.w/.scale-.expected)<0.1);
          check "Resizing a shared dialog must preserve its mounted node"
            (List.exists ((=) dialog) (Lui_store.preorder store));
          check "A resized shared dialog must stay centered"
            (abs_float (rect.x/.scale-.(width-.expected)/.2.)<0.1))
          [1440.;600.;320.;1024.;800.;1440.]);
      check "Disposing a shared dialog must remove its viewport subscription"
        (listener_count ()=before))
      ["new-graph",Some 500.;"parity-short-content",None]) [1.;2.]);
  print_endline "native shared short-content dialog resize and disposal: OK")

let () = with_test_entry (fun () ->
  let module A = Lui_window.Assembly in
  let module W = Lui_window in
  let previous_width=Host.inner_width () and previous_height=Host.inner_height ()
  and previous_flush= !Runtime.app_flush in
  Fun.protect ~finally:(fun () ->
    Host.set_window_size previous_width previous_height;Runtime.app_flush:=previous_flush) (fun () ->
    List.iter (fun scale ->
      Host.set_window_size 1280. 720.;
      let surface = A.create ~layout:(module Lui_layout) ~scale_cell:(ref scale)
        ~text:{measure=(fun _ _ -> 80.*.scale,20.*.scale);text_ops=(fun _ _ _ _ -> []);
          hit_text=(fun _ _ ~lx:_ ~ly:_ ~lw:_ ~lh:_ -> 0);
          caret_ops=(fun _ _ ~lw:_ ~lh:_ ->
            {W.Ui.c_before=Fun.id;c_after=Fun.id;c_up=Fun.id;c_down=Fun.id;
             c_rect=(fun _ -> 0.,0.,20.*.scale)})}
        ~renderer:{Lui_host.name="settings-scroll-test";render=(fun _ -> Bytes.empty)}
        ~width:(int_of_float (1280.*.scale)) ~height:(int_of_float (720.*.scale)) () in
      let previous_worker= !Runtime.worker and previous_settings= !Settings_state.st in
      Runtime.worker:=Some {Worker_client.invoke_fn=(fun name _ -> match name with
        | "thread-api/get-file-content" | "thread-api/pull" -> Js.Promise.resolve Wire.Nil
        | _ -> failwith ("Unexpected settings fixture request: " ^ name));
        on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
      Settings_state.st:=None;
      let opened=ref None in
      let app = Lui_app.create (A.backend surface (profile MacOS GenericHost))
        Model.initial (fun m () -> m) (fun ctx ms _ ->
          let state=Signal.state ctx.Lui_ui.ui_scheduler false in
          opened:=Some state;
          Lui_elements.column [Lui_elements.if_ ~test:(Signal.value state)
            (Dialogs_view.dialog_view "settings" ms)]) in
      Runtime.app_flush:=(fun () -> ignore (Lui_app.flush app));
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app);
        Runtime.worker:=previous_worker;Settings_state.st:=previous_settings) (fun () ->
        ignore (Lui_app.start app);ignore (Lui_app.flush app);
        ignore (A.store_changed surface);ignore (A.repaint surface);
        Signal.set (Option.get !opened) true;
        ignore (Lui_app.flush app);ignore (A.store_changed surface);ignore (A.repaint surface);
        let store=A.store surface in
        let find key=List.find (fun id -> Lui_store.string_prop store id "style-class"=Some key) (Lui_store.preorder store) in
        let aside=find "settings-aside" and article=find "settings-article" in
        List.iter (fun form ->
          let bounds=W.Rects.get (A.rects surface) form in
          let cells=Lui_store.child_ids store form in
          let label=W.Rects.get (A.rects surface) (List.nth cells 0)
          and control=W.Rects.get (A.rects surface) (List.nth cells 1) in
          let gap=match Lui_store.prop store form "gap" with
            | Some (IntValue value) -> float_of_int value
            | _ -> failwith "Settings form is missing its typed gap" in
          check "Settings label and control must not overlap"
            (control.x-.label.x-.label.w >= (gap-.1.)*.scale);
          check "Settings controls must align to the trailing edge"
            (abs_float (control.x+.control.w-.bounds.x-.bounds.w)<=1.))
          (List.filter (fun id -> Lui_store.string_prop store id "style-class"=Some "it")
            (Lui_store.preorder store));
        let rect=W.Rects.get (A.rects surface) article in
        ignore (A.handle surface (W.Input.Move ((rect.x+.rect.w/.2.)/.scale,(rect.y+.80.*.scale)/.scale)));
        ignore (A.handle surface (W.Input.Wheel (0.,-2000.)));ignore (A.repaint surface);
        let offset=W.Ui.scroll_offset (A.ui surface) in
        check "Settings wheel input must scroll the article rather than its outer dialog" (offset article>0.);
        let rec stationary id =
          check "Settings navigation must remain stationary while the article scrolls" (offset id=0.);
          Option.iter stationary (Lui_store.parent store id) in
        stationary aside;
        let keymap=List.find (fun id -> Lui_store.string_prop store id "accessibility-identifier"=Some "keymap") (Lui_store.preorder store) in
        List.iter (fun width ->
          Host.set_window_size width 720.;Platform.emit_event "resize" (Js.Json.JObject []);
          Lui_host.resize (A.host surface) ~width:(int_of_float (width*.scale))
            ~height:(int_of_float (720.*.scale)) ~scale;
          ignore (Lui_app.flush app);ignore (A.store_changed surface);ignore (A.repaint surface);
          let nav=W.Rects.get (A.rects surface) aside and body=W.Rects.get (A.rects surface) article in
          if width<768. then (
            let control=W.Rects.get (A.rects surface) keymap in
            check "Narrow Settings must contain the full Keymap navigation control"
              (control.h>0. && control.y>=nav.y && control.y+.control.h<=nav.y+.nav.h);
            check "Narrow Settings must stack the article below its navigation"
              (body.y>=nav.y+.nav.h-.0.1 && abs_float (body.x-.nav.x)<0.1))
          else (
            check "Wide Settings must restore its fixed navigation width"
              (abs_float (nav.w/.scale-.214.)<0.1);
            check "Wide Settings must place the article beside its navigation"
              (abs_float (body.x-.nav.x-.nav.w)<0.1);
            check "Wide Settings must restore Keymap navigation"
              ((W.Rects.get (A.rects surface) keymap).h>0.))) [500.;1280.;500.;1280.];
        let general =
          List.find
            (fun id ->
              Lui_store.string_prop store id "accessibility-identifier"
              = Some "general")
            (Lui_store.preorder store)
        in
        let rec in_general id =
          id = general
          || Option.fold ~none:false ~some:in_general (Lui_store.parent store id)
        in
        let label =
          List.find
            (fun id -> Lui_store.kind store id = "text" && in_general id)
            (Lui_store.preorder store)
        in
        let paint =
          Lui_scene.create
            ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:64 ~h:64)
            ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:64 ~h:64)
        in
        let engine =
          Text_engine.create
            ~scene:(fun () -> paint)
            ~scale:(fun () -> scale)
            ~store:(fun () -> store)
        in
        let first_glyph = ref None in
        Lui_paint.paint
          {
            Lui_paint.default_hooks with
            color_of = Theme_vars.color_of;
            layout =
              (fun id ->
                Lui_paint.placement_of_rect (W.Rects.get (A.rects surface) id));
            text_ops =
              (fun id region color text ->
                let ops = Text_engine.text_ops engine id region color text in
                if id = label then
                  first_glyph :=
                    List.find_map
                      (function Lui_scene.Glyphs g -> Some g.gstart | _ -> None)
                      ops;
                ops);
          }
          store paint
          ~width:(int_of_float (1280. *. scale))
          ~height:(int_of_float (720. *. scale))
          ~scale
          ~clear:(Lui_scene.color 255 255 255 255);
        let opacity =
          Option.bind !first_glyph (fun start ->
              List.find_map
                (function
                  | Lui_scene.Glyphs g when g.gstart = start -> Some g.gopacity
                  | _ -> None)
                paint.ops)
        in
        check
          "Shared navigation text must paint at the reference ninety-percent opacity"
          (Option.fold ~none:false
             ~some:(fun value -> abs_float (value -. 0.9) < 0.000001)
             opacity);
        let failures = ref [] in
        let expect label condition =
          if not condition then failures := label :: !failures
        in
        let refresh () =
          ignore (Lui_app.flush app);
          ignore (A.store_changed surface);
          ignore (A.repaint surface)
        in
        let rect id = W.Rects.get (A.rects surface) id in
        let inner = find "cp__settings-inner" in
        let dialog =
          List.find
            (fun id -> Lui_store.kind store id = "dialog")
            (Lui_store.preorder store)
        in
        let nav_id name =
          List.find
            (fun id ->
              Lui_store.string_prop store id "accessibility-identifier" = Some name)
            (Lui_store.preorder store)
        in
        let features = nav_id "features" in
        let visible id =
          let r = rect id and frame = rect dialog in
          r.h > 0. && r.y >= frame.y
          && r.y +. r.h <= frame.y +. frame.h
          && List.mem id
               (W.hit_path store (A.rects surface)
                  ~x:(r.x +. (r.w /. 2.))
                  ~y:(r.y +. (r.h /. 2.)))
        in
        let apply actions =
          List.iter
            (function
              | W.Dispatch event -> ignore (Lui_app.dispatch_event app event)
              | _ -> ())
            actions;
          refresh ()
        in
        let wheel id amount =
          let r = rect id in
          apply
            (A.handle surface
               (W.Input.Move
                  ((r.x +. (r.w /. 2.)) /. scale, (r.y +. (r.h /. 2.)) /. scale)));
          apply (A.handle surface (W.Input.Wheel (0., amount)))
        in
        List.iter
          (fun (width, height) ->
            Settings_state.set_tab "general";
            refresh ();
            Host.set_window_size width height;
            Platform.emit_event "resize" (Js.Json.JObject []);
            Lui_host.resize (A.host surface)
              ~width:(int_of_float (width *. scale))
              ~height:(int_of_float (height *. scale))
              ~scale;
            refresh ();
            let label =
              Printf.sprintf "Settings at %.0fx%.0f/%g" width height scale
            in
            expect
              (label ^ " must keep both dialog borders outside the bounded content")
              (abs_float ((((rect dialog).h -. (rect inner).h) /. scale) -. 2.) < 0.1);
            List.iter
              (fun name ->
                expect
                  (label ^ " must preserve 32-point navigation rows: " ^ name)
                  (abs_float (((rect (nav_id name)).h /. scale) -. 32.) < 0.1))
              [ "general"; "editor"; "keymap"; "advanced"; "features" ];
            if width >= 768. && height >= 360. then
              expect
                (label ^ " must expose Features before scrolling like the reference")
                (visible features);
            if width >= 768. then (
              let before = W.Ui.scroll_offset (A.ui surface) article in
              wheel aside (-2000.);
              expect
                (label ^ " navigation scrolling must not move the article")
                (W.Ui.scroll_offset (A.ui surface) article = before));
            List.iter (fun (name, control) ->
              if name = "keymap" && width < 768. then wheel features 2000.;
              expect
                (label ^ " must expose a hit-testable category: " ^ name)
                (visible control);
              if visible control then (
                let r = rect control in
                let x, y =
                  ((r.x +. (r.w /. 2.)) /. scale, (r.y +. (r.h /. 2.)) /. scale)
                in
                apply
                  (A.handle surface
                     (W.Input.Button_down (x, y, W.Input.Left, 1, W.Input.mods_none)));
                apply
                  (A.handle surface
                     (W.Input.Button_up (x, y, W.Input.Left, W.Input.mods_none)));
                expect
                  (label ^ " must activate the category: " ^ name)
                  ((Settings_state.value ()).tab = name)))
              ["features", features; "keymap", keymap];
            if width < 768. && height < 500. then (
              Settings_state.set_tab "general";
              refresh ();
              wheel aside (-2000.);
              expect
                (label ^ " must scroll the stacked settings frame to its article")
                (W.Ui.scroll_offset (A.ui surface) inner > 0.);
              let nav = rect aside in
              List.iter (fun name ->
                let control = rect (nav_id name) in
                expect
                  (label ^ " must contain the full navigation category: " ^ name)
                  (control.h > 0. && control.y >= nav.y
                   && control.y +. control.h <= nav.y +. nav.h))
                ["general"; "editor"; "keymap"; "advanced"; "features"]);
            expect
              (label ^ " must retain navigation nodes across resize")
              (nav_id "features" = features))
          [
            (1080., 360.);
            (1080., 320.);
            (500., 360.);
            (500., 320.);
            (500., 720.);
            (1280., 720.);
          ];
        List.iter prerr_endline (List.rev !failures);
        check
          "Settings navigation must remain readable and reachable in short windows"
          (!failures = []))) [1.;2.]);
  print_endline "native Settings article owns scrolling independently of navigation: OK")

let () = with_test_entry (fun () ->
  let module A = Lui_window.Assembly in
  let module W = Lui_window in
  let previous_width=Host.inner_width () and previous_height=Host.inner_height ()
  and previous_flush= !Runtime.app_flush in
  Fun.protect ~finally:(fun () ->
    Host.set_window_size previous_width previous_height;Runtime.app_flush:=previous_flush) (fun () ->
    List.iter (fun scale ->
      Host.set_window_size 1280. 720.;
      let surface = A.create ~layout:(module Lui_layout) ~scale_cell:(ref scale)
        ~text:{measure=(fun _ _ -> 80.*.scale,20.*.scale);text_ops=(fun _ _ _ _ -> []);
          hit_text=(fun _ _ ~lx:_ ~ly:_ ~lw:_ ~lh:_ -> 0);
          caret_ops=(fun _ _ ~lw:_ ~lh:_ ->
            {W.Ui.c_before=Fun.id;c_after=Fun.id;c_up=Fun.id;c_down=Fun.id;
             c_rect=(fun _ -> 0.,0.,20.*.scale)})}
        ~renderer:{Lui_host.name="responsive-form-test";render=(fun _ -> Bytes.empty)}
        ~width:(int_of_float (600.*.scale)) ~height:(int_of_float (300.*.scale)) () in
      let app = Lui_app.create (A.backend surface (profile MacOS GenericHost))
        () (fun m () -> m) (fun ctx _ _ ->
          let value=Signal.state ctx.Lui_ui.ui_scheduler "" in
          Ui_components.form_row ~key:"form"
            ~label:(Lui_elements.text ~value:"Field" [])
            ~control:(Lui_elements.input ~accessibility_identifier:"responsive-input" ~height:32
              ~text_signal:(Signal.value value)
              ~on_input:(fun next -> Signal.set value next) []) ()) in
      Runtime.app_flush:=(fun () -> ignore (Lui_app.flush app));
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        ignore (Lui_app.start app);ignore (Lui_app.flush app);
        let store=A.store surface in
        let form=List.find (fun id -> Lui_store.string_prop store id "style-class"=Some "it") (Lui_store.preorder store) in
        let cells=Lui_store.child_ids store form in
        let input=List.find (fun id -> Lui_store.string_prop store id "accessibility-identifier"=Some "responsive-input") (Lui_store.preorder store) in
        ignore (Lui_app.dispatch_event app (TextChanged (input,"Retained café 中文 😀")));
        List.iter (fun viewport ->
          let width=if viewport<640. then viewport-.32. else 600. in
          Host.set_window_size viewport 720.;Platform.emit_event "resize" (Js.Json.JObject []);
          Lui_host.resize (A.host surface) ~width:(int_of_float (width*.scale))
            ~height:(int_of_float (300.*.scale)) ~scale;
          ignore (Lui_app.flush app);ignore (A.store_changed surface);ignore (A.repaint surface);
          let label=W.Rects.get (A.rects surface) (List.nth cells 0)
          and control=W.Rects.get (A.rects surface) (List.nth cells 1) in
          if viewport<640. then
            check "Narrow form controls must stack after their labels"
              (abs_float (control.x-.label.x)<0.1 && control.y>=label.y+.label.h)
          else check "Wide form labels fill the space up to the trailing control"
            (abs_float (control.x-.label.x-.label.w-.12.*.scale)<0.1
             && abs_float (control.x+.control.w-.width*.scale)<0.1);
          check "Responsive form resize must retain input identity and text"
            (Lui_store.child_ids store form=cells
             && Lui_store.string_prop store input "text"=Some "Retained café 中文 😀"))
          [1280.;500.;900.;500.;1280.])) [1.;2.]);
  print_endline "native shared responsive form columns and retained input: OK")

let () = with_test_entry (fun () ->
  let previous_mode = !Theme_vars.mode and previous_accent = !Theme_vars.accent in
  let failures = ref [] in
  let expect message value = if not value then failures := message :: !failures in
  Fun.protect ~finally:(fun () ->
    Theme_vars.set_accent previous_accent;
    Theme_vars.set_dark (previous_mode=Lui_theme.Dark)) (fun () ->
    List.iter (fun accent ->
      Theme_vars.set_accent accent;
      List.iter (fun dark ->
        Theme_vars.set_dark dark;
        List.iter (fun scale -> List.iter (fun active -> List.iter (fun color ->
          let store=Lui_store.create () in
          let backend={backend_profile=profile MacOS GenericHost;
            apply_batch=(fun batch -> Lui_store.apply_batch store batch;true)} in
          let app=Lui_app.create backend () (fun model () -> model)
            (fun ctx _ _ -> Lui_elements.column ~padding:16 ~cross:`start
              [Settings_appearance.accent_swatch
                 ~current:(Signal.constant ctx.ui_scheduler (if active then color else "other"))
                 ~choose:ignore 0 color;
               Ui_components.option_card ~key:"preview"
                 ~thumbnail:(Lui_elements.box ~width:92 ~height:63 ~background:"#ffffff" [])
                 ~label:"Preview" ~selected_signal:(Signal.constant ctx.Lui_ui.ui_scheduler active)
                 ~on_press:(fun _ -> ()) ()]) in
          Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
            ignore (Lui_app.start app);ignore (Lui_app.flush app);
            let layout=Lui_layout.create () in
            Lui_layout.sync ~scale ~width:(200.*.scale) ~height:(220.*.scale) layout store;
            let scene=Lui_scene.create
              ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:1 ~h:1)
              ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:1 ~h:1) in
            Lui_paint.paint {Lui_paint.default_hooks with
              layout=Lui_layout.layout_hook layout;color_of=Theme_vars.color_of;
              shadow_of=Lui_paint.parse_shadows Theme_vars.color_of}
              store scene ~width:(int_of_float (200.*.scale))
              ~height:(int_of_float (220.*.scale)) ~scale ~clear:(Lui_scene.color 0 0 0 0);
            let button=List.find (fun id -> Lui_store.kind store id="button") (Lui_store.preorder store) in
            let r=Option.get (Lui_layout.rect layout button) in
            let ring_id=List.hd (Lui_store.child_ids store button) in
            let ring_bounds=Option.get (Lui_layout.rect layout ring_id) in
            let dot=Option.get (Lui_layout.rect layout (List.hd (Lui_store.child_ids store ring_id))) in
            let context=Printf.sprintf "accent=%s dark=%b scale=%g active=%b color=%s"
              accent dark scale active color in
            expect ("Swatch hit bounds surround the 20 point color: " ^ context)
              (r.w=28.*.scale && r.h=28.*.scale && dot.w=20.*.scale && dot.h=20.*.scale
               && dot.x=r.x+.4.*.scale && dot.y=r.y+.4.*.scale);
            expect ("Only the selected swatch has a ring: " ^ context)
              (List.exists (function Lui_scene.Shadow shadow ->
                shadow.scast=ring_bounds && not shadow.sinset && shadow.sblur=0.
                && shadow.srect=r | _ -> false) scene.ops = active);
            if color<>"none" then begin
              let fill=Option.get (Theme_vars.color_of ("var(--rx-" ^ color ^ "-09)")) in
              expect ("Swatch retains the full palette color: " ^ context)
                (List.exists (function Lui_scene.Fill f ->
                  f.frect=dot && f.fcolor=fill && f.fopacity=1.
                  | _ -> false) scene.ops)
            end;
            let frame=List.find (fun id -> Lui_store.kind store id="stack") (Lui_store.preorder store) in
            let bounds=Option.get (Lui_layout.rect layout frame) in
            let selected=List.exists (function Lui_scene.Fill f ->
              f.frect=bounds && f.fopacity>0.
              && f.fborder=(2.*.scale,2.*.scale,2.*.scale,2.*.scale)
              && f.fborder_color=Option.get (Theme_vars.color_of "var(--ls-link-text-color)")
              && f.fopacity=1. | _ -> false) scene.ops in
            expect ("Only the active preview paints its full-opacity link-color ring: " ^ context)
              (selected=active);
            Lui_paint.paint {Lui_paint.default_hooks with
              layout=Lui_layout.layout_hook layout;color_of=Theme_vars.color_of;
              shadow_of=Lui_paint.parse_shadows Theme_vars.color_of;
              state_of=(fun id -> if id=button then
                {Lui_paint.state_neutral with focused=true;focus_visible=true}
                else Lui_paint.state_neutral)}
              store scene ~width:(int_of_float (200.*.scale))
              ~height:(int_of_float (220.*.scale)) ~scale ~clear:(Lui_scene.color 0 0 0 0);
            let focus_layers=List.filter_map (function
              | Lui_scene.Shadow shadow when shadow.scast=r && not shadow.sinset ->
                Some (shadow.scolor,(shadow.srect.w-.r.w)/.(2.*.scale))
              | _ -> None) scene.ops in
            expect ("Keyboard focus has its own themed offset and ring: " ^ context)
              (focus_layers=
                [Option.get (Theme_vars.color_of "hsl(var(--ring))"),3.;
                 Option.get (Theme_vars.color_of "hsl(var(--background))"),1.]))) ["none";"logseq";"orange"]) [false;true]) [1.;2.]) [false;true])
      ["logseq";"orange"]);
  List.iter prerr_endline (List.rev !failures);
  check "Native theme preview and accent outline paint" (!failures=[]);
  print_endline "native theme preview and accent outline paint: OK")

let () = with_test_entry (fun () ->
  let module A=Lui_window.Assembly in
  let module W=Lui_window in
  List.iter (fun (scale,compact) ->
    let surface=A.create ~layout:(module Lui_layout) ~scale_cell:(ref scale)
      ~text:{measure=(fun _ _ -> 80.*.scale,20.*.scale);text_ops=(fun _ _ _ _ -> []);
        hit_text=(fun _ _ ~lx:_ ~ly:_ ~lw:_ ~lh:_ -> 0);
        caret_ops=(fun _ _ ~lw:_ ~lh:_ ->
          {W.Ui.c_before=Fun.id;c_after=Fun.id;c_up=Fun.id;c_down=Fun.id;
           c_rect=(fun _ -> 0.,0.,20.*.scale)})}
      ~renderer:{Lui_host.name="font-checkbox-test";render=(fun _ -> Bytes.empty)}
      ~width:(int_of_float (600.*.scale)) ~height:(int_of_float (200.*.scale)) () in
    let app=Lui_app.create (A.backend surface (profile MacOS GenericHost))
      () (fun model () -> model) (fun ctx _ _ ->
        if compact then (Settings_state.ensure ctx;
          Lui_elements.column ~gap:16 (Settings_page.appearance_rows ctx))
        else Lui_elements.column [Settings_appearance.editor_font_row ();Settings_appearance.accent_row ()]) in
    Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
      ignore (Lui_app.start app);ignore (Lui_app.flush app);
      ignore (A.store_changed surface);ignore (A.repaint surface);
      let store=A.store surface in
      let checkbox=List.find_opt (fun id -> Lui_store.kind store id="checkbox"
        && Lui_store.string_prop store id "text"=Some (I18n.t "settings.general/editor-font-set-global"))
        (Lui_store.preorder store) in
      check "Global font checkbox must own its visible caption and accessible name" (checkbox<>None);
      let checkbox=Option.get checkbox in
      check "Global font caption must inherit the application's body color"
        (Lui_store.prop store checkbox "foreground"=None);
      check "Application checkbox indicators must use the shared neutral state borders"
        (Lui_store.string_prop store checkbox "indicator-border-color"=Some "var(--lx-checkbox-border)"
         && Lui_store.string_prop store checkbox "checked-indicator-border-color"=Some "hsl(var(--border))");
      check "Global font caption opacity must be separate from its indicator"
        (Lui_store.float_prop store checkbox "label-opacity"=Some 0.7);
      let accent=List.find (fun id -> Lui_store.string_prop store id "accessibility-identifier"
        =Some "settings-accent") (Lui_store.preorder store) in
      check "Accent group contains both rows of hit targets"
        ((W.Rects.get (A.rects surface) accent).h/.scale>=60.);
      let swatches=List.filter (fun id -> Lui_store.kind store id="button"
        && List.exists (fun color -> Lui_store.string_prop store id "accessibility-label"
          = Some (Settings_appearance.color_label color))
          ("none" :: "logseq" :: Settings_appearance.color_names))
        (Lui_store.preorder store) in
      check "Accent palette exposes every color exactly once" (List.length swatches=16);
      let swatch_rect index=W.Rects.get (A.rects surface) (List.nth swatches index) in
      let first=swatch_rect 0 and second=swatch_rect 1 and next_row=swatch_rect 8 in
      let grid=Option.get (Lui_store.parent store (List.hd swatches)) in
      let grid_bounds=W.Rects.get (A.rects surface) grid in
      check "Both accent palettes have the same width" (abs_float (grid_bounds.w/.scale-.252.)<0.1);
      check "Accent palette preserves eight 28-point controls with a four-point gap"
        (abs_float (first.w/.scale-.28.)<0.1
         && abs_float ((second.x-.first.x)/.scale-.32.)<0.1
         && abs_float ((next_row.y-.first.y)/.scale-.32.)<0.1
         && abs_float (next_row.x-.first.x)<0.1);
      let bounds=W.Rects.get (A.rects surface) checkbox in
      check "Global font caption must remain inside the checkbox hit region" (bounds.w>80.*.scale);
      check "Global font checkbox must not add wrapper border chrome"
        (match Lui_store.prop store checkbox "border-width" with
         | None | Some (IntValue 0) -> true | _ -> false);
      let form=List.find (fun id -> Lui_store.string_prop store id "style-class"=Some "it"
        && Lui_query.is_desc store checkbox id)
        (Lui_store.preorder store) in
      let label=List.hd (Lui_store.child_ids store form) in
      let label_bounds=W.Rects.get (A.rects surface) label in
      let form_bounds=W.Rects.get (A.rects surface) form in
      check "Font label must remain centered in its control group"
        (abs_float (label_bounds.y+.label_bounds.h/.2.-.form_bounds.y-.form_bounds.h/.2.)<0.1);
      check "Font row uses its regular or compact intrinsic control height"
        (abs_float (form_bounds.h/.scale-.(if compact then 72. else 80.))<0.1);
      let gap = 12. in
      check "Font controls share the trailing edge and leave room for their label"
        ((bounds.x-.label_bounds.x-.label_bounds.w)/.scale>=gap-.0.1
         && abs_float (bounds.x+.bounds.w-.form_bounds.x-.form_bounds.w)<0.1);
      check "Font checkbox must follow the 40-point buttons by 12 points"
        (abs_float ((bounds.y-.form_bounds.y)/.scale-.52.)<0.1
         && abs_float (bounds.h/.scale-.(if compact then 20. else 28.))<0.1);
      let x=(bounds.x+.bounds.w-.10.*.scale)/.scale
      and y=(bounds.y+.bounds.h/.2.)/.scale in
      ignore (A.handle surface (W.Input.Move (x,y)));
      ignore (A.handle surface (W.Input.Button_down (x,y,W.Input.Left,1,W.Input.mods_none)));
      let actions=A.handle surface (W.Input.Button_up (x,y,W.Input.Left,W.Input.mods_none)) in
      let toggles=List.filter (function W.Dispatch (ToggleChanged (id,_)) -> id=checkbox | _ -> false) actions in
      check "Clicking the global font caption must toggle exactly once" (List.length toggles=1);
      check "Clicking the global font caption must focus its control" (W.Ui.focused (A.ui surface)=checkbox);
      let keyboard=A.handle surface (W.Input.Key_down (W.Input.Space,W.Input.mods_none,false)) in
      check "Space after a caption click must toggle the same checkbox"
        (List.exists (function W.Dispatch (ToggleChanged (id,_)) -> id=checkbox | _ -> false) keyboard)))
    [1.,false;2.,false;1.,true;2.,true];
  print_endline "native font row and labeled checkbox geometry/input: OK")

let () =
  with_test_entry (fun () ->
      let previous_mode = !Theme_vars.mode
      and previous_accent = !Theme_vars.accent in
      let previous_sidebar = !Sidebar_state.st_ref
      and previous_model_signal = !Sidebar_state.model_signal in
      let previous_light = Hashtbl.copy Theme_vars.light_overrides
      and previous_dark = Hashtbl.copy Theme_vars.dark_overrides in
      let failures = ref [] in
      let expect message condition =
        if not condition then failures := message :: !failures
      in
      Fun.protect
        ~finally:(fun () ->
          Sidebar_state.st_ref := previous_sidebar;
          Sidebar_state.model_signal := previous_model_signal;
          List.iter
            (fun (target, saved) ->
              Hashtbl.reset target;
              Hashtbl.iter (Hashtbl.replace target) saved)
            [
              (Theme_vars.light_overrides, previous_light);
              (Theme_vars.dark_overrides, previous_dark);
            ];
          Theme_vars.set_accent previous_accent;
          Theme_vars.rebuild Lui_theme.Light;
          Theme_vars.rebuild Lui_theme.Dark;
          Theme_vars.set_dark (previous_mode = Lui_theme.Dark))
        (fun () ->
          List.iter
            (fun scale ->
              reset_view_state ();
              Sidebar_state.st_ref := None;
              Sidebar_state.model_signal := None;
              let store = Lui_store.create () in
              let backend =
                {
                  backend_profile = profile MacOS GenericHost;
                  apply_batch =
                    (fun batch ->
                      Lui_store.apply_batch store batch;
                      true);
                }
              in
              let registry = Lui_extension.registry () in
              Logseq_el.register_all registry;Logseq_katex.register registry;
              Logseq_codemirror.register registry;
              Logseq_editor.register registry;
              let app =
                Lui_app.create_with_extensions backend registry
                  { Model.initial with route = Model.Not_found "/missing" }
                  (fun model _ -> model)
                  View.view
              in
              Fun.protect
                ~finally:(fun () -> ignore (Lui_app.dispose app))
                (fun () ->
                  ignore (Lui_app.start app);
                  ignore (Lui_app.flush app);
                  let scene =
                    Lui_scene.create
                      ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:1 ~h:1)
                      ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:1 ~h:1)
                  in
                  let root =
                    List.find
                      (fun id ->
                        Lui_store.string_prop store id
                          "accessibility-identifier"
                        = Some "app-container-wrapper")
                      (Lui_store.preorder store)
                  in
                  let verify name =
                    let ink = ref None in
                    Lui_paint.paint
                      {
                        Lui_paint.default_hooks with
                        color_of = Theme_vars.color_of;
                        layout =
                          (fun _ ->
                            Lui_paint.placement_of_rect
                              (Lui_scene.rect 0. 0. (400. *. scale)
                                 (80. *. scale)));
                        text_ops =
                          (fun _ _ color text ->
                            if text = "404" then ink := Some color;
                            []);
                      }
                      store scene ~width:1280 ~height:720 ~scale
                      ~clear:(Lui_scene.color 255 255 255 255);
                    let expected =
                      match
                        Theme_vars.color_of
                          "var(--lx-gray-12, var(--ls-primary-text-color, \
                           hsl(var(--foreground))))"
                      with
                      | Some color -> color
                      | None ->
                          failwith
                            ("Unresolved body color " ^ name ^ ": "
                            ^ Option.value ~default:"invalid"
                                (Theme_vars.resolve_value
                                   "var(--lx-gray-12, \
                                    var(--ls-primary-text-color, \
                                    hsl(var(--foreground))))"))
                    in
                    expect
                      ("Shared body foreground must resolve in every palette: "
                     ^ name)
                      (Option.bind
                         (Lui_store.string_prop store root "foreground")
                         Theme_vars.color_of
                      = Some expected);
                    let background =
                      Option.get
                        (Theme_vars.color_of
                           "var(--lx-gray-01, var(--ls-primary-background-color, \
                            hsl(var(--background))))")
                    in
                    expect
                      ("Shared body background must resolve in every palette: "
                     ^ name)
                      (Option.bind
                         (Lui_store.string_prop store root "background")
                         Theme_vars.color_of
                      = Some background);
                    expect
                      ("Shared body background must paint the root: " ^ name)
                      (List.exists
                         (function
                           | Lui_scene.Fill fill -> fill.fcolor = background
                           | _ -> false)
                         scene.Lui_scene.ops);
                    if name = "none" then begin
                      let reference =
                        if !Theme_vars.mode = Lui_theme.Dark then
                          Lui_scene.color 242 242 242 255
                        else Lui_scene.color 2 8 23 255
                      in
                      expect
                        "Unaccented body must retain its authored foreground"
                        (expected = reference)
                    end;
                    expect
                      ("Application text must inherit the stylesheet body \
                        color: " ^ name)
                      (!ink = Some expected)
                  in
                  List.iter
                    (fun mode ->
                      let snapshot = Ui_theme.snapshot mode in
                      Theme_vars.install_snapshot
                        (Yojson.Safe.to_string
                           (`Assoc
                              [
                                ( "mode",
                                  `String
                                    (if mode = Ui_theme.Dark then "dark"
                                     else "light") );
                                ( "vars",
                                  `Assoc
                                    (List.map
                                       (fun (key, value) ->
                                         (key, `String value))
                                       snapshot.vars) );
                              ]));
                      Theme_vars.set_dark (mode = Ui_theme.Dark);
                      List.iter
                        (fun accent ->
                          Theme_vars.set_accent accent;
                          verify accent)
                        [ "logseq"; "orange"; "blue"; "pink"; "none" ];
                      let background =
                        Option.get
                          (Theme_vars.resolve_value "var(--background)")
                      in
                      Theme_vars.set_var "--background" "120 100% 25%";
                      verify "custom unaccented background";
                      Theme_vars.set_var "--background" background;
                      let foreground =
                        Option.get
                          (Theme_vars.resolve_value "var(--foreground)")
                      in
                      Theme_vars.set_var "--foreground" "120 100% 25%";
                      verify "custom unaccented foreground";
                      Theme_vars.set_var "--foreground" foreground;
                      Theme_vars.set_var "--lx-gray-12" "#123456";
                      verify "custom body ink")
                    [ Ui_theme.Light; Ui_theme.Dark ];
                  let paragraph =
                    List.find
                      (fun id ->
                        Lui_store.kind store id = "paragraph"
                        && Lui_store.string_prop store id "text"
                           = Some (I18n.t "page/not-found-desc"))
                      (Lui_store.preorder store)
                  in
                  List.iter
                    (fun (value, size) ->
                      Theme_vars.set_var "--ls-page-text-size" value;
                      expect
                        ("Application body text must honor the stylesheet font \
                          size: " ^ value)
                        (Text_engine.font_of store paragraph
                        |> Lui_text.size = size))
                    [ ("18px", 18.); ("2em", 32.); ("0.875rem", 14.) ]))
            [ 1.; 2. ]);
      List.iter prerr_endline (List.rev !failures);
      check "Application body typography must inherit shared theme tokens"
        (!failures = []);
      print_endline "native application body foreground inheritance: OK")

let () =
  with_test_entry (fun () ->
      let previous_mode = !Theme_vars.mode in
      let previous_light = Hashtbl.copy Theme_vars.light_overrides
      and previous_dark = Hashtbl.copy Theme_vars.dark_overrides in
      let failures = ref [] in
      let expect message condition =
        if not condition then failures := message :: !failures
      in
      Fun.protect
        ~finally:(fun () ->
          List.iter
            (fun (target, saved) ->
              Hashtbl.reset target;
              Hashtbl.iter (Hashtbl.replace target) saved)
            [
              (Theme_vars.light_overrides, previous_light);
              (Theme_vars.dark_overrides, previous_dark);
            ];
          Theme_vars.rebuild Lui_theme.Light;
          Theme_vars.rebuild Lui_theme.Dark;
          Theme_vars.set_dark (previous_mode = Lui_theme.Dark))
        (fun () ->
          List.iter
            (fun content_sized ->
              let store = Lui_store.create () in
              let backend =
                {
                  backend_profile = profile MacOS GenericHost;
                  apply_batch =
                    (fun batch ->
                      Lui_store.apply_batch store batch;
                      true);
                }
              in
              let copy key =
                Lui_elements.paragraph ~key ~accessibility_identifier:key
                  ~value:"Portal\ncontent" []
              in
              let app =
                Lui_app.create backend ()
                  (fun () () -> ())
                  (fun _ _ _ ->
                    Ui_components.with_props
                      [
                        Ui_components.Prop.font_size "var(--ls-page-text-size)";
                        Ui_components.Prop.line_height "2";
                      ]
                      (Lui_elements.column
                         [
                           copy "page-font-sample";
                           Ui_components.overlay_typography
                             (Lui_elements.box
                                [
                                  Ui_components.dialog ~key:"base-font-dialog"
                                    ~content_sized
                                    [
                                      copy "dialog-font-sample";
                                      Lui_elements.paragraph
                                        ~key:"explicit-font-sample"
                                        ~accessibility_identifier:
                                          "explicit-font-sample"
                                        ~font_size:"14px" ~line_height:"20px"
                                        ~value:"Portal\ncontent" [];
                                    ];
                                  Ui_components.with_props
                                    [
                                      Ui_components.Prop.font_size "14px";
                                      Ui_components.Prop.line_height "20px";
                                    ]
                                    (Lui_elements.column
                                       [ copy "explicit-dialog-font-sample" ]);
                                ]);
                         ]))
              in
              Fun.protect
                ~finally:(fun () -> ignore (Lui_app.dispose app))
                (fun () ->
                  ignore (Lui_app.start app);
                  ignore (Lui_app.flush app);
                  let find key =
                    List.find
                      (fun id ->
                        Lui_store.string_prop store id
                          "accessibility-identifier"
                        = Some key)
                      (Lui_store.preorder store)
                  in
                  let scene =
                    Lui_scene.create
                      ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:64 ~h:64)
                      ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:64 ~h:64)
                  in
                  List.iter
                    (fun mode ->
                      Theme_vars.set_dark mode;
                      List.iter
                        (fun (value, page_size) ->
                          Theme_vars.set_var "--ls-page-text-size" value;
                          let page = find "page-font-sample" in
                          expect
                            ("Page text must retain configured size " ^ value)
                            (Lui_text.size (Text_engine.font_of store page)
                            = page_size);
                          List.iter
                            (fun scale ->
                              let engine =
                                Text_engine.create
                                  ~scene:(fun () -> scene)
                                  ~scale:(fun () -> scale)
                                  ~store:(fun () -> store)
                              in
                              List.iter
                                (fun (key, size, pitch) ->
                                  let id = find key in
                                  let label =
                                    Printf.sprintf "%s at %s/%g/%b/%b" key value
                                      scale mode content_sized
                                  in
                                  expect
                                    (label
                                   ^ " must preserve the shared dialog font \
                                      boundary")
                                    (Lui_text.size
                                       (Text_engine.font_of store id)
                                    = size);
                                  expect
                                    (label
                                   ^ " must preserve the shared dialog line \
                                      height")
                                    (Text_engine.line_height_of store id
                                    = Some pitch);
                                  let _, height =
                                    Text_engine.measure_text engine id
                                      "Portal\ncontent"
                                  in
                                  expect
                                    (label
                                   ^ " must measure both lines at the declared \
                                      pitch")
                                    (abs_float (height -. (2. *. pitch *. scale))
                                    < 0.01))
                                [
                                  ("dialog-font-sample", 16., 24.);
                                  ("explicit-font-sample", 14., 20.);
                                  ("explicit-dialog-font-sample", 14., 20.);
                                ])
                            [ 1.; 2. ])
                        [ ("18px", 18.); ("2em", 32.); ("0.875rem", 14.) ])
                    [ false; true ]))
            [ false; true ]);
      List.iter prerr_endline (List.rev !failures);
      check "Shared dialogs must keep body typography outside page font sizing"
        (!failures = []);
      print_endline
        "native shared dialog font-size and line-height boundary: OK")


let () =
  with_test_entry (fun () ->
      let store = Lui_store.create () in
      let backend =
        {
          backend_profile = profile MacOS GenericHost;
          apply_batch =
            (fun batch ->
              Lui_store.apply_batch store batch;
              true);
        }
      in
      let app =
        Lui_app.create backend ()
          (fun () () -> ())
          (fun _ _ _ ->
            Lui_elements.column ~foreground:"var(--rx-gray-12)"
              [ Ui_components.date_picker ~week_starts_on:0 ~month_label:I18n.calendar_month_label ~day_label:I18n.calendar_day_label ~translate:I18n.t ~on_pick:ignore ])
      in
      ignore (Lui_app.start app);
      ignore (Lui_app.flush app);
      let find_identifier name =
        List.find
          (fun id ->
            Lui_store.string_prop store id "accessibility-identifier"
            = Some name)
          (Lui_store.preorder store)
      in
      let today = Dates.fields (Dates.date_now ()) in
      let today_id =
        find_identifier
          (Printf.sprintf "calendar-day-%04d-%02d-%02d" today.year today.month
             today.day)
      in
      ignore
        (Lui_app.dispatch_event app (Press (find_identifier "calendar-month")));
      ignore (Lui_app.flush app);
      let item =
        List.find
          (fun id -> Lui_store.kind store id = "menu-item")
          (Lui_store.preorder store)
      in
      let layout = Lui_layout.create () in
      let failures = ref [] in
      let expect message condition =
        if not condition then failures := message :: !failures
      in
      List.iter
        (fun (mode, accent, background, foreground) ->
          let snapshot = Ui_theme.snapshot mode in
          Theme_vars.install_snapshot
            (Yojson.Safe.to_string
               (`Assoc
                  [
                    ( "mode",
                      `String (if mode = Ui_theme.Dark then "dark" else "light")
                    );
                    ( "vars",
                      `Assoc
                        (List.map
                           (fun (key, value) -> (key, `String value))
                           snapshot.vars) );
                  ]));
          Theme_vars.set_dark (mode = Ui_theme.Dark);
          Theme_vars.set_accent accent;
          Lui_layout.sync ~scale:1. ~width:600. ~height:700. layout store;
          let scene =
            Lui_scene.create
              ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:1 ~h:1)
              ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:1 ~h:1)
          in
          let today_ink = ref None and item_ink = ref None in
          Lui_paint.paint
            {
              Lui_paint.default_hooks with
              color_of = Theme_vars.color_of;
              layout = Lui_layout.layout_hook layout;
              state_of =
                (fun id ->
                  if id = item then
                    {
                      Lui_paint.state_neutral with
                      hovered = true;
                      focused = true;
                      focus_visible = true;
                      selected = true;
                    }
                  else Lui_paint.state_neutral);
              text_ops =
                (fun id _ color _ ->
                  if id = today_id then today_ink := Some color;
                  if id = item then item_ink := Some color;
                  []);
            }
            store scene ~width:600 ~height:700 ~scale:1.
            ~clear:(Lui_scene.color 255 255 255 255);
          let filled id color =
            let rect = Option.get (Lui_layout.rect layout id) in
            List.exists
              (function
                | Lui_scene.Fill fill ->
                    fill.frect = rect && fill.fcolor = color
                | _ -> false)
              scene.ops
          in
          let context =
            accent ^ if mode = Ui_theme.Dark then "/dark" else "/light"
          in
          expect
            ("Calendar today background differs from the reference: " ^ context)
            (filled today_id background);
          expect
            ("Calendar today foreground differs from the reference: " ^ context)
            (!today_ink = Some foreground);
          expect
            ("Calendar month menu loses the shared neutral highlight: "
           ^ context)
            (filled item
               (Option.get
                  (Theme_vars.color_of "var(--lx-gray-05, hsl(var(--muted)))")));
          let rgba = function
            | None -> "none"
            | Some c -> Printf.sprintf "%d,%d,%d,%d" c.Lui_scene.r c.g c.b c.a
          in
          expect
            ("Calendar month menu inverts text on a neutral highlight: "
           ^ context ^ " actual=" ^ rgba !item_ink ^ " expected="
            ^ rgba (Theme_vars.color_of "var(--rx-gray-12)"))
            (!item_ink = Theme_vars.color_of "var(--rx-gray-12)"))
        [
          ( Ui_theme.Light,
            "logseq",
            Lui_scene.color 237 237 237 255,
            Lui_scene.color 23 23 23 255 );
          ( Ui_theme.Dark,
            "logseq",
            Lui_scene.color 0 56 77 255,
            Lui_scene.color 237 237 237 255 );
          ( Ui_theme.Light,
            "blue",
            Lui_scene.color 237 237 237 255,
            Lui_scene.color 23 23 23 255 );
          ( Ui_theme.Dark,
            "blue",
            Lui_scene.color 40 40 40 255,
            Lui_scene.color 237 237 237 255 );
        ];
      ignore (Lui_app.dispose app);
      Theme_vars.set_accent "logseq";
      Theme_vars.set_dark false;
      List.iter prerr_endline (List.rev !failures);
      check "Native calendar and month menu theme parity" (!failures = []);
      print_endline "native calendar and month menu theme parity: OK")


let () =
  with_test_entry (fun () ->
      let store = Lui_store.create () in
      let backend =
        {
          backend_profile = profile MacOS GenericHost;
          apply_batch =
            (fun batch ->
              Lui_store.apply_batch store batch;
              true);
        }
      in
      let variants = [ `default; `destructive; `secondary; `outline; `ghost ] in
      let app =
        Lui_app.create backend ()
          (fun () () -> ())
          (fun _ _ _ ->
            Lui_elements.column ~gap:16 ~padding:12
              (List.mapi
                 (fun index variant ->
                   Ui_components.button ~variant ~text:"Sample"
                     ~accessibility_identifier:
                       ("focus-sample-" ^ string_of_int index)
                     [])
                 variants
              @ [ Ui_components.date_picker ~week_starts_on:0 ~month_label:I18n.calendar_month_label ~day_label:I18n.calendar_day_label ~translate:I18n.t ~on_pick:ignore ]
              ))
      in
      ignore (Lui_app.start app);
      ignore (Lui_app.flush app);
      let find_identifier name =
        List.find
          (fun id ->
            Lui_store.string_prop store id "accessibility-identifier"
            = Some name)
          (Lui_store.preorder store)
      in
      let failures = ref [] in
      let expect message condition =
        if not condition then failures := message :: !failures
      in
      let layout = Lui_layout.create () in
      List.iter
        (fun mode ->
          let snapshot = Ui_theme.snapshot mode in
          Theme_vars.install_snapshot
            (Yojson.Safe.to_string
               (`Assoc
                  [
                    ( "mode",
                      `String (if mode = Ui_theme.Dark then "dark" else "light")
                    );
                    ( "vars",
                      `Assoc
                        (List.map
                           (fun (key, value) -> (key, `String value))
                           snapshot.vars) );
                  ]));
          Theme_vars.set_dark (mode = Ui_theme.Dark);
          List.iter
            (fun accent ->
              Theme_vars.set_accent accent;
              List.iter
                (fun scale ->
                  Lui_layout.sync ~scale ~width:(600. *. scale)
                    ~height:(1000. *. scale) layout store;
                  List.iteri
                    (fun index _ ->
                      let id =
                        find_identifier ("focus-sample-" ^ string_of_int index)
                      in
                      let scene =
                        Lui_scene.create
                          ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:1 ~h:1)
                          ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:1 ~h:1)
                      in
                      Lui_paint.paint
                        {
                          Lui_paint.default_hooks with
                          color_of = Theme_vars.color_of;
                          shadow_of =
                            Lui_paint.parse_shadows Theme_vars.color_of;
                          layout = Lui_layout.layout_hook layout;
                          state_of =
                            (fun target ->
                              {
                                Lui_paint.state_neutral with
                                focused = target = id;
                                focus_visible = target = id;
                              });
                        }
                        store scene
                        ~width:(int_of_float (600. *. scale))
                        ~height:(int_of_float (1000. *. scale))
                        ~scale ~clear:(Lui_scene.color 0 0 0 0);
                      let r = Option.get (Lui_layout.rect layout id) in
                      let has_outline grow color =
                        let region =
                          Lui_scene.rect
                            (r.x -. (grow *. scale))
                            (r.y -. (grow *. scale))
                            (r.w +. (2. *. grow *. scale))
                            (r.h +. (2. *. grow *. scale))
                        in
                        List.exists
                          (function
                            | Lui_scene.Fill f ->
                                f.frect = region && f.fborder_color = color
                                && f.fborder
                                   = ( 2. *. scale,
                                       2. *. scale,
                                       2. *. scale,
                                       2. *. scale )
                            | Lui_scene.Shadow s ->
                                s.srect = region && s.scolor = color
                                && s.sblur = 0. && not s.sinset
                            | _ -> false)
                          scene.ops
                      in
                      let context =
                        Printf.sprintf "variant=%d accent=%s dark=%b scale=%g"
                          index accent (mode = Ui_theme.Dark) scale
                      in
                      expect
                        ("Button focus must not add an offset or outer ring: " ^ context)
                        (not (has_outline 2. (Option.get (Theme_vars.color_of "background"))
                              || has_outline 4. (Option.get (Theme_vars.color_of "ring")))))
                    variants;
                  let field = find_identifier "calendar-date-input" in
                  let year = find_identifier "calendar-year" in
                  let year_insets = Lui_paint.text_placement_of store year in
                  expect
                    "Calendar year text includes its border and zero vertical padding"
                    (year_insets.tp_pad_top = 1.
                    && year_insets.tp_pad_bottom = 1.);
                  let scene =
                    Lui_scene.create
                      ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:1 ~h:1)
                      ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:1 ~h:1)
                  in
                  let engine =
                    Text_engine.create
                      ~scene:(fun () -> scene)
                      ~scale:(fun () -> scale)
                      ~store:(fun () -> store)
                  in
                  let region = Option.get (Lui_layout.rect layout field) in
                  let _, x, _ =
                    Text_engine.text_layout engine field region "2026-10-18"
                  in
                  expect
                    "Calendar input ink includes twelve-point padding and its border"
                    (abs_float (x -. region.x -. (13. *. scale)) < 0.001))
                [ 1.; 2. ])
            [ "logseq"; "blue" ])
        [ Ui_theme.Light; Ui_theme.Dark ];
      ignore (Lui_app.dispose app);
      Theme_vars.set_accent "logseq";
      Theme_vars.set_dark false;
      List.iter prerr_endline (List.rev !failures);
      check "Shared buttons and calendar input must use portable form styling"
        (!failures = []);
      print_endline "native shared button focus and calendar text insets: OK")


let () =
  with_test_entry (fun () ->
      let store = Lui_store.create () in
      let backend =
        {
          backend_profile = profile MacOS GenericHost;
          apply_batch =
            (fun batch ->
              Lui_store.apply_batch store batch;
              true);
        }
      in
      let app =
        Lui_app.create backend ""
          (fun value () -> value)
          (fun _ value _ ->
            Lui_elements.column ~gap:12
              [
                Ui_components.date_picker ~week_starts_on:0 ~month_label:I18n.calendar_month_label ~day_label:I18n.calendar_day_label ~translate:I18n.t ~on_pick:ignore;
                Properties_menu.text_form_view ~title_v:"Title"
                  ~desc_v:"Description" ~title_placeholder:"Title"
                  ~desc_placeholder:"Description" (fun _ _ _ -> Js.Promise.resolve ());
                Lui_elements.box ~accessibility_identifier:"password-sample"
                  [
                    (Lui_elements.scoped (fun context ->
                      let model = Signal.constant context.Lui_ui.ui_scheduler Model.initial in
                      (Publish_view.body model)));
                  ];
                Ui_components.search_row ~key:"standard-search"
                  ~placeholder:"Search" ~text_signal:value ~on_text:ignore ();
                Lui_elements.box ~accessibility_identifier:"borderless-search"
                  [
                    Ui_components.search_row ~key:"bare" ~borderless:true
                      ~placeholder:"Search" ~text_signal:value ~on_text:ignore
                      ();
                  ];
                Lui_elements.box ~accessibility_identifier:"authored-search"
                  [
                    Ui_components.search_row ~key:"authored"
                      ~background:"#010203" ~borderless:true
                      ~placeholder:"Search" ~text_signal:value ~on_text:ignore
                      ();
                  ];
                Ui_components.cmdk_input_row ~key:"palette-row"
                  [
                    Ui_components.cmdk_search_input ~key:"palette-field"
                      ~placeholder:"Search" ~text_signal:value ~on_text:ignore
                      ();
                  ];
              ])
      in
      ignore (Lui_app.start app);
      ignore (Lui_app.flush app);
      let find_kind kind =
        List.find
          (fun id -> Lui_store.kind store id = kind)
          (Lui_store.preorder store)
      in
      let secret = "Draft café 中文 😀" in
      ignore
        (Lui_app.dispatch_event app
           (TextChanged (find_kind "secure-field", secret)));
      ignore (Lui_app.flush app);
      let failures = ref [] in
      let expect message condition =
        if not condition then failures := message :: !failures
      in
      let find_identifier name =
        List.find
          (fun id ->
            Lui_store.string_prop store id "accessibility-identifier"
            = Some name)
          (Lui_store.preorder store)
      in
      let rec inside ancestor id =
        id = ancestor
        ||
        match Lui_store.parent store id with
        | Some parent -> inside ancestor parent
        | None -> false
      in
      let field_inside ancestor =
        List.find
          (fun id ->
            inside ancestor id
            && List.mem (Lui_store.kind store id) [ "input"; "search-field" ])
          (Lui_store.preorder store)
      in
      let bare = field_inside (find_identifier "borderless-search") in
      let authored = field_inside (find_identifier "authored-search") in
      let palette =
        List.find
          (fun id ->
            Lui_store.string_prop store id "style-class"
            = Some "cp__cmdk-search-input")
          (Lui_store.preorder store)
      in
      let standard_fields () =
        List.filter
          (fun id ->
            List.mem (Lui_store.kind store id)
              [
                "input";
                "text-field";
                "secure-field";
                "search-field";
                "textarea";
              ]
            && not (List.mem id [ bare; authored; palette ]))
          (Lui_store.preorder store)
      in
      List.iter
        (fun mode ->
          let snapshot = Ui_theme.snapshot mode in
          Theme_vars.install_snapshot
            (Yojson.Safe.to_string
               (`Assoc
                  [
                    ( "mode",
                      `String (if mode = Ui_theme.Dark then "dark" else "light")
                    );
                    ( "vars",
                      `Assoc
                        (List.map
                           (fun (key, value) -> (key, `String value))
                           snapshot.vars) );
                  ]));
          Theme_vars.set_dark (mode = Ui_theme.Dark);
          List.iter
            (fun accent ->
              Theme_vars.set_accent accent;
              List.iter
                (fun scale ->
                  List.iter
                    (fun visible ->
                      let secret_id =
                        List.find
                          (fun id ->
                            inside (find_identifier "password-sample") id
                            && List.mem (Lui_store.kind store id)
                                 [ "input"; "secure-field" ])
                          (Lui_store.preorder store)
                      in
                      if Lui_store.kind store secret_id = "input" <> visible
                      then begin
                        let toggle =
                          List.find
                            (fun id ->
                              Lui_store.string_prop store id
                                "accessibility-label"
                              = Some
                                  (I18n.t
                                     (if visible then "publish/show-password"
                                      else "publish/hide-password")))
                            (Lui_store.preorder store)
                        in
                        ignore (Lui_app.dispatch_event app (Press toggle));
                        ignore (Lui_app.flush app)
                      end;
                      let scene =
                        Lui_scene.create
                          ~mask_atlas:
                            (Lui_scene.Atlas.create ~bpp:1 ~w:128 ~h:128)
                          ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:1 ~h:1)
                      in
                      let engine =
                        Text_engine.create
                          ~scene:(fun () -> scene)
                          ~scale:(fun () -> scale)
                          ~store:(fun () -> store)
                      in
                      let layout = Lui_layout.create () in
                      let measure id text width _ =
                        Some
                          (Text_engine.pad_size store id ~scale
                             (Text_engine.measure_text ~width engine id text))
                      in
                      Lui_layout.sync ~measure ~scale ~width:(600. *. scale)
                        ~height:(1200. *. scale) layout store;
                      Lui_paint.paint
                        {
                          Lui_paint.default_hooks with
                          color_of = Theme_vars.color_of;
                          layout = Lui_layout.layout_hook layout;
                        }
                        store scene
                        ~width:(int_of_float (600. *. scale))
                        ~height:(int_of_float (1200. *. scale))
                        ~scale ~clear:(Lui_scene.color 0 0 0 0);
                      let fills id =
                        let rect = Option.get (Lui_layout.rect layout id) in
                        List.filter_map
                          (function
                            | Lui_scene.Fill f when f.frect = rect -> Some f
                            | _ -> None)
                          scene.ops
                      in
                      let background =
                        Option.get
                          (Theme_vars.color_of "hsl(var(--background))")
                      in
                      let border =
                        Option.get (Theme_vars.color_of "hsl(var(--border))")
                      in
                      let context =
                        Printf.sprintf "%s dark=%b scale=%g visible=%b" accent
                          (mode = Ui_theme.Dark) scale visible
                      in
                      List.iter
                        (fun id ->
                          let own = fills id in
                          expect
                            ("Application field must use the reference \
                              background: " ^ Lui_store.kind store id ^ " "
                           ^ context)
                            (List.exists
                               (fun f -> f.Lui_scene.fcolor = background)
                               own);
                          expect
                            ("Application field must use the reference border: "
                           ^ Lui_store.kind store id ^ " " ^ context)
                            (List.exists
                               (fun f ->
                                 f.Lui_scene.fborder_color = border
                                 && f.fborder = (scale, scale, scale, scale))
                               own);
                          expect
                            ("Application field must retain rounded corners: "
                           ^ context)
                            (List.exists
                               (fun f ->
                                 f.Lui_scene.fradii
                                 = ( 6. *. scale,
                                     6. *. scale,
                                     6. *. scale,
                                     6. *. scale ))
                               own))
                        (standard_fields ());
                      expect
                        ("Calendar month must use the common application \
                          border: " ^ context)
                        (List.exists
                           (fun f -> f.Lui_scene.fborder_color = border)
                           (fills (find_identifier "calendar-month")));
                      List.iter
                        (fun id ->
                          expect
                            ("Custom borderless fields must stay transparent: "
                           ^ context)
                            (not
                               (List.exists
                                  (fun f -> f.Lui_scene.fcolor = background)
                                  (fills id))))
                        [ bare; palette ];
                      expect
                        ("An authored search background must remain intact: "
                       ^ context)
                        (List.exists
                           (fun f ->
                             f.Lui_scene.fcolor = Lui_scene.color 1 2 3 255)
                           (fills authored));
                      let secret_id =
                        List.find
                          (fun id ->
                            inside (find_identifier "password-sample") id
                            && List.mem (Lui_store.kind store id)
                                 [ "input"; "secure-field" ])
                          (Lui_store.preorder store)
                      in
                      expect
                        ("Password visibility must preserve Unicode content: "
                       ^ context)
                        (Lui_store.string_prop store secret_id "text"
                        = Some secret))
                    [ false; true ])
                [ 1.; 2. ])
            [ "logseq"; "blue" ])
        [ Ui_theme.Light; Ui_theme.Dark ];
      ignore (Lui_app.dispose app);
      Theme_vars.set_accent "logseq";
      Theme_vars.set_dark false;
      List.iter prerr_endline (List.rev !failures);
      check
        "Application form colors and authored overrides must match both hosts"
        (!failures = []);
      print_endline "native application form colors and authored overrides: OK")

let () = with_test_entry (fun () ->
  let failures = ref [] in
  let expect message condition =
    if not condition then failures:=message::!failures
  in
  let previous_menus = Sys.getenv_opt "LOGSEQ_NATIVE_MENUS" in
  let previous_flush = !Runtime.app_flush
  and previous_popups = !Views_popup.open_popups
  and previous_stack = !Views_popup.stack_cells
  and previous_open = !Views_popup.open_cells in
  Fun.protect ~finally:(fun () ->
    (match previous_menus with
     | None -> Unix.unsetenv "LOGSEQ_NATIVE_MENUS"
     | Some value -> Unix.putenv "LOGSEQ_NATIVE_MENUS" value);
    Runtime.app_flush:=previous_flush;
    Views_popup.open_popups:=previous_popups;
    Views_popup.stack_cells:=previous_stack;
    Views_popup.open_cells:=previous_open) (fun () ->
    List.iter (fun scale ->
      Views_popup.open_popups:=[];
      Views_popup.stack_cells := [];
      Views_popup.open_cells := [];
      let host = Lui_host.create ~hooks:Lui_paint.default_hooks
        ~layout:(module Lui_layout)
        ~measure:(fun _ _ _ _ -> Some (80.*.scale,20.*.scale))
        ~renderer:{Lui_host.name="popup-edge-test";render=(fun _ -> Bytes.empty)}
        ~width:(int_of_float (640.*.scale))
        ~height:(int_of_float (600.*.scale)) ~scale () in
      Lui_host.set_reduced_motion host true;
      let app = Lui_app.create (Lui_host.backend host (profile MacOS GenericHost)) ()
        (fun () () -> ()) (fun _ _ _ ->
          Lui_elements.column ~grow:1.
            [Lui_elements.button ~accessibility_identifier:"popup-edge-trigger"
               ~margin_left:320 ~margin_top:300 ~width:24 ~height:24 ~text:"T" [];
             Views_popup.layer]) in
      let flush () = ignore (Lui_app.flush app);ignore (Lui_host.repaint host) in
      Runtime.app_flush:=flush;
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        ignore (Lui_app.start app);flush ();
        let anchor = Ui_dom_native.el_of
          (Js.Json.JObject ["id",Js.Json.JString "popup-edge-trigger"]) in
        let open_popup kind align_end = match kind with
          | "menu" | "native" ->
              Unix.putenv "LOGSEQ_NATIVE_MENUS" (if kind = "native" then "1" else "0");
              Views_popup.show_menu ~anchor ~align_end
                [Views_popup.MSub ("Group by", [Views_popup.MItem ("Action",ignore)]);
                 Views_popup.MItem ("Export",ignore)]
          | "select" -> Views_popup.show_select ~anchor ~align_end
              ~items:(Views_popup.fixed_items []) ~placeholder:"Filter"
              ~on_chosen:(fun _ _ _ -> ()) ()
          | _ -> Views_popup.show_custom ~anchor ~align_end ~cls:"edge-fixture"
              (Lui_elements.text ~value:"Content" []) in
        List.iter (fun kind -> List.iter (fun align_end ->
          open_popup kind align_end;flush ();
          let store = Lui_host.store host in
          let find test = List.find test (Lui_store.preorder store) in
          let trigger = find (fun id -> Lui_store.string_prop store id
            "accessibility-identifier"=Some "popup-edge-trigger") in
          let popup = find (fun id -> Lui_store.kind store id="popover") in
          let rect id = Option.get (Lui_host.layout_rect host id) in
          let near a b = abs_float (a-.b)<0.1*.scale in
          let label = Printf.sprintf "%s align-end=%b scale=%g: " kind align_end scale in
          if kind = "native" && Host_platform.is_macos then begin
            expect (label ^ "AppKit menu lost its submenu or actions")
              (Option.is_some (Host_interaction.native_menu_spec store popup ~x:0. ~y:0.));
            let position rect_of =
              Host_interaction.native_menu_position store popup ~rect_of ~window_scale:1. in
            expect (label ^ "must wait for the first trigger layout")
              (position (fun _ -> None) = `Awaiting_anchor);
            expect (label ^ "must anchor to the trigger on first open")
              (match position (fun id -> if id = trigger then Some (rect id) else None) with
               | `At_anchor (`Assoc props) ->
                   let r = rect trigger in
                   List.assoc "x" props = `Float r.x && List.assoc "y" props = `Float r.y
                   && List.assoc "width" props = `Float r.w && List.assoc "height" props = `Float r.h
                   && List.assoc "side" props = `String "below"
                   && List.assoc "align" props = `String (if align_end then "end" else "start")
               | _ -> false)
          end;
          if kind="select" then begin
            let input = find (fun id -> Lui_store.kind store id="input") in
            expect (label ^ "search text differs from the reference sixteen-point font")
              (Lui_text.size (Text_engine.font_of store input)=16.);
            expect (label ^ "search text differs from the reference twenty-four-point line")
              (Text_engine.line_height_of store input=Some 24.)
          end;
          let below () =
            let a=rect trigger and p=rect popup in
            expect (label ^ "popup adds a gap below its retained trigger")
              (near p.y (a.y+.a.h)) in
          below ();
          Lui_host.resize host ~width:(int_of_float (640.*.scale))
            ~height:(int_of_float (340.*.scale)) ~scale;
          ignore (Lui_host.repaint host);
          let a=rect trigger and p=rect popup in
          expect (label ^ "flipped popup adds a gap above its retained trigger")
            (near (p.y+.p.h) a.y);
          Lui_host.resize host ~width:(int_of_float (640.*.scale))
            ~height:(int_of_float (600.*.scale)) ~scale;
          ignore (Lui_host.repaint host);
          below ();
          Views_popup.close_all ()) [false;true]) ["menu";"select";"custom";"native"]))
      [1.;2.]);
  List.iter prerr_endline (List.rev !failures);
  check "Native view popup trigger-edge placement" (!failures=[]);
  print_endline "native view popup trigger-edge placement: OK")

let () = with_test_entry (fun () ->
  let failures = ref [] in
  let expect message condition = if not condition then failures := message :: !failures in
  let cases =
    [ (2024,1,31),"ArrowRight",false,(2024,2,1);
      (2024,1,1),"ArrowLeft",false,(2023,12,31);
      (2024,1,31),"ArrowDown",false,(2024,2,7);
      (2024,3,1),"ArrowUp",false,(2024,2,23);
      (2024,1,31),"Home",false,(2024,1,28);
      (2024,1,31),"End",false,(2024,2,3);
      (2024,3,31),"PageUp",false,(2024,2,29);
      (2023,1,31),"PageDown",false,(2023,2,28);
      (2024,2,29),"PageDown",true,(2025,2,28);
      (2024,2,29),"PageUp",true,(2023,2,28);
      (2024,12,31),"PageDown",false,(2025,1,31);
      (2024,3,10),"ArrowRight",false,(2024,3,11) ] in
  List.iter (fun ((y,m,d),key,shift,(ey,em,ed)) ->
      let store = Lui_store.create () in
      let backend = {backend_profile=profile MacOS GenericHost;
        apply_batch=(fun batch -> Lui_store.apply_batch store batch;true)} in
      let picked = ref [] in
      let app = Lui_app.create backend () (fun () () -> ()) (fun _ _ _ ->
        Ui_components.date_picker ~week_starts_on:0 ~month_label:I18n.calendar_month_label ~day_label:I18n.calendar_day_label ~translate:I18n.t ~on_pick:(fun date -> picked:=date::!picked)) in
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        ignore (Lui_app.start app);ignore (Lui_app.flush app);
        let ui = Lui_window.Ui.create () and rects = Lui_window.Rects.create () in
        ignore (Lui_window.Ui.store_changed ui store);
        let ids () = Lui_store.preorder store in
        let find name = List.find (fun id -> Lui_store.string_prop store id "accessibility-identifier"=Some name) (ids ()) in
        let day_name y m d = Printf.sprintf "calendar-day-%04d-%02d-%02d" y m d in
        let send event = ignore (Lui_app.dispatch_event app event);ignore (Lui_app.flush app) in
        send (TextChanged (find "calendar-year",string_of_int y));
        send (Press (find "calendar-month"));
        let month_name = (Ui_components.calendar_month_names I18n.t).(m-1) in
        let month = List.find (fun id -> Lui_store.kind store id="menu-item"
          && Lui_store.string_prop store id "text"=Some month_name) (ids ()) in
        send (Press month);
        if y=2024 && m=1 then
          expect "Native date buttons must expose complete calendar dates"
            (Lui_store.string_prop store (find (day_name 2024 1 31))
              "accessibility-label"=Some "Wednesday, January 31st, 2024");
        ignore (Lui_window.Ui.store_changed ui store);
        let roving () = List.filter (fun id ->
          Lui_store.string_prop store id "style-class"=Some "ui__calendar-day"
          && Lui_query.data_attr store id "tabindex"=Some "0") (ids ()) in
        let label = Printf.sprintf "%04d-%02d-%02d %s shift=%b" y m d key shift in
        expect (label^" requires one date in the Tab sequence") (List.length (roving ())=1);
        let start = find (day_name y m d) in
        let original_days = List.filter (fun id -> Lui_store.string_prop store id "style-class"=Some "ui__calendar-day") (ids ()) in
        Lui_window.Ui.set_focused ui store start;
        let navigation = match key with
          | "ArrowRight" -> Lui_window.Input.Arrow_right | "ArrowLeft" -> Arrow_left
          | "ArrowUp" -> Arrow_up | "ArrowDown" -> Arrow_down
          | "Home" -> Home | "End" -> End | "PageUp" -> Page_up | "PageDown" -> Page_down
          | _ -> assert false in
        let dispatch input =
          List.iter (function Lui_window.Dispatch event -> ignore (Lui_app.dispatch_event app event) | _ -> ())
            (Lui_window.Ui.handle ui store rects input);
          ignore (Lui_app.flush app);ignore (Lui_window.Ui.store_changed ui store) in
        dispatch (Lui_window.Input.Key_down (navigation,{Lui_window.Input.mods_none with shift},false));
        if y=ey && m=em then
          expect (label^" must retain date nodes while focus moves within the month")
            (List.for_all (Lui_store.mem store) original_days);
        let target = List.find_opt (fun id -> Lui_store.string_prop store id "accessibility-identifier"=Some (day_name ey em ed)) (ids ()) in
        expect (label^" must transfer actual native focus to the target date")
          (Some (Lui_window.Ui.focused ui)=target);
        expect (label^" must move the single Tab stop with focus") (List.map Option.some (roving ())=[target]);
        expect (label^" must not commit during navigation") (!picked=[]);
        if Some (Lui_window.Ui.focused ui)=target then begin
          dispatch (Lui_window.Input.Key_down (Lui_window.Input.Return,Lui_window.Input.mods_none,false));
          expect (label^" must commit the focused date once on Enter")
            (List.map Dates.journal_day_of !picked=[ey*10000+em*100+ed])
        end)) cases;
  List.iter prerr_endline (List.rev !failures);
  check "Native calendar keyboard navigation and date commitment" (!failures=[]);
  print_endline "native calendar keyboard navigation and date commitment: OK")

let () = with_test_entry (fun () ->
  let store = Lui_store.create () in
  let backend = {backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch;true)} in
  let app = Lui_app.create backend () (fun () () -> ()) (fun _ _ _ ->
    Ui_components.date_picker ~week_starts_on:0 ~month_label:I18n.calendar_month_label ~day_label:I18n.calendar_day_label ~translate:I18n.t ~on_pick:ignore) in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
    ignore (Lui_app.start app);ignore (Lui_app.flush app);
    let ids = Lui_store.preorder store in
    let find name = List.find (fun id -> Lui_store.string_prop store id "accessibility-identifier"=Some name) ids in
    let prev = find "calendar-prev" and next = find "calendar-next"
    and month = find "calendar-month" and year = find "calendar-year"
    and natural = find "calendar-date-input" in
    let day = List.find (fun id -> Lui_store.string_prop store id "style-class"=Some "ui__calendar-day"
      && Lui_query.data_attr store id "tabindex"=Some "0") ids in
    let failures = ref [] in
    let expect message condition = if not condition then failures:=message::!failures in
    let ui = Lui_window.Ui.create () and rects = Lui_window.Rects.create () in
    ignore (Lui_window.Ui.store_changed ui store);
    expect "Standalone calendar opening must focus previous-month navigation"
      (Lui_window.Ui.focused ui=prev);
    let traverse ~shift expected = List.iter (fun target ->
      ignore (Lui_window.Ui.handle ui store rects
        (Lui_window.Input.Key_down (Lui_window.Input.Tab,{Lui_window.Input.mods_none with shift},false)));
      expect (Printf.sprintf "Calendar Tab shift=%b must focus %s" shift
        (Option.get (Lui_store.string_prop store target "accessibility-identifier")))
        (Lui_window.Ui.focused ui=target)) expected in
    traverse ~shift:false [next;month;year;day;natural];
    traverse ~shift:true [day;year;month;next;prev];
    let layout = Lui_layout.create () in
    List.iter (fun scale ->
      Lui_layout.sync ~scale ~width:(300.*.scale) ~height:(700.*.scale)
        ~measure:(fun _ text _ _ -> Some (float_of_int (String.length text)*.7.*.scale,20.*.scale)) layout store;
      let rect id = Option.get (Lui_layout.rect layout id) in
      let p=rect prev and n=rect next and m=rect month and y=rect year in
      let near actual expected = abs_float (actual-.expected)<0.01 in
      expect "Calendar caption controls must use the reference eight-point gap"
        (near (y.x-.m.x-.m.w) (8.*.scale));
      expect "Calendar navigation must retain its independent right-aligned geometry"
        (near (p.x-.m.x) (200.*.scale) && near (n.x-.p.x) (40.*.scale)
         && near p.y m.y && near y.y m.y && near n.y m.y)) [1.;2.];
    List.iter prerr_endline (List.rev !failures);
    check "Native calendar initial focus, traversal and header geometry" (!failures=[]);
    print_endline "native calendar initial focus, traversal and header geometry: OK"))

let () = with_test_entry (fun () ->
  let module W = Wire in
  let previous_worker = !Runtime.worker and previous_model = !Runtime.read_model
  and previous_flush = !Runtime.app_flush
  and previous_reload = !Runtime.reload_current_view
  and previous_dialog = !Properties_dialog.current
  and previous_signal = !Properties_dialog.current_sig
  and previous_overlays = !Properties_state.view_overlays_state in
  let failures = ref [] in
  let expect message value = if not value then failures:=message::!failures in
  let map entries = W.Map (List.map (fun (key,value) -> W.Keyword key,value) entries) in
  let initial_ms = Ui_services.time_of_fields
    {year=2024;month=1;day=31;hours=13;minutes=45;seconds=0;ms=0;wday=0} in
  Fun.protect ~finally:(fun () ->
    Runtime.worker:=previous_worker;Runtime.read_model:=previous_model;
    Runtime.reload_current_view:=previous_reload;
    Runtime.app_flush:=previous_flush;Properties_dialog.current:=previous_dialog;
    Properties_dialog.current_sig:=previous_signal;Properties_state.view_overlays_state:=previous_overlays) (fun () ->
    Runtime.reload_current_view:=(fun () -> Js.Promise.resolve ());
    List.iter (fun (entry,is_datetime) ->
      let ty = if is_datetime then "datetime" else "date" in
      let ident=if is_datetime then "logseq.property/deadline" else "test/calendar-date" in
      let prop=map ["db/id",W.Int 101;"db/ident",W.Keyword ident;
        "block/title",W.String "Date fixture";"logseq.property/type",W.Keyword ty] in
      let selected = if is_datetime then W.Float initial_ms
        else map ["db/id",W.Int 901;"block/journal-day",W.Int 20240131] in
      let block=map ["block/uuid",W.Uuid "date-owner";
        ident,(if is_datetime then selected else W.Tagged("datascript/Entity",map ["db/id",W.Int 901]))] in
      let writes = ref [] and journal_days = ref [] in
      Runtime.worker:=Some {Worker_client.invoke_fn=(fun name args ->
        Js.Promise.resolve (match name,args with
          | "thread-api/entity",[_; W.Int 901] -> selected
          | "thread-api/entity",[_; W.List [W.Keyword "block/uuid";_]] -> block
          | "thread-api/get-blocks",[_;W.Array [request]] ->
              W.Array [map ["id",Option.get (Properties_data.getf request "id");"block",block]]
          | "thread-api/entity",[_; W.List [W.Keyword "db/ident";W.Keyword id]] when id=ident -> prop
          | "thread-api/entity",_ -> map ["db/id",W.Int 102;"db/ident",W.Keyword "logseq.property/status";
              "block/title",W.String "Status"]
          | "thread-api/get-property-closed-values",_ | "thread-api/get-all-properties",_ -> W.List []
          | "thread-api/get-journal-page-by-day",[_;W.Int day] ->
              journal_days:=day::!journal_days;map ["db/id",W.Int 902]
          | "thread-api/apply-outliner-ops",_ -> writes:=args::!writes;W.Nil
          | _ -> failwith ("Unexpected calendar fixture request: "^name)));
        on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
      Runtime.read_model:=(fun () -> {Model.initial with repo=Some "calendar-fixture";
        graph_config=map ["start-of-week",W.Int 0]});
      Properties_dialog.current:=None;Properties_dialog.current_sig:=None;
      Properties_state.view_overlays_state:=None;
      let store=Lui_store.create () in
      let backend={backend_profile=profile MacOS GenericHost;
        apply_batch=(fun batch -> Lui_store.apply_batch store batch;true)} in
      let ctx : Properties_value.ctx = {owner_key="date-fixture";jump_owner=Jump_state.owner ~scope:"main" ~container:("date-fixture");block_uuid="date-owner";block_id=Some 100;
        refresh=(fun () -> ());is_page=false;class_schema=false} in
      let refresh_cell = ref (fun () -> ()) in
      let app=Lui_app.create backend () (fun () () -> ()) (fun context _ _ ->
        let revision=Signal.state context.Lui_ui.ui_scheduler 0 in
        refresh_cell:=(fun () -> Signal.set revision (Signal.get_state revision+1));
        Lui_elements.column
          [ (if entry="dialog" then Lui_elements.spacer [] else
              reactive (fun _ -> Lui_elements.column ~key:"cell-owner"
                [Properties_value.date_view ~hover:None ctx
                  (map ["property-id",W.Keyword ident;"property",prop;"value",selected])])
                (Signal.value revision));
            Properties_view.overlays ]) in
      Runtime.app_flush:=(fun () -> ignore (Lui_app.flush app));
      let settle () = for _=1 to 12 do Host.drain ();ignore (Lui_app.flush app) done in
      Fun.protect ~finally:(fun () -> Properties_dialog.close ();ignore (Lui_app.dispose app)) (fun () ->
        ignore (Lui_app.start app);settle ();
        if entry="dialog" then Properties_dialog.open_dialog
          ~phase:(Properties_dialog.Value_edit prop)
          {uuid="date-owner";uuids=["date-owner";"date-other"];db_id=Some 100;is_tag=false;title="Date fixture"}
        else (
          let edit=List.find (fun id -> Lui_store.string_prop store id "accessibility-label"=Some (I18n.t "ui/edit"))
            (Lui_store.preorder store) in
          ignore (Lui_app.dispatch_event app (Press edit)));
        settle ();
        let ids ()=Lui_store.preorder store in
        let find name=List.find_opt (fun id -> Lui_store.string_prop store id "accessibility-identifier"=Some name) (ids ()) in
        let label=entry^"/"^ty in
        expect (label^": opening must not write a value") (!writes=[]);
        expect (label^": property editing must use the shared calendar") (Option.is_some (find "calendar-month"));
        expect (label^": property calendars inherit the graph's Monday start")
          (List.find_opt (fun id -> match Lui_store.string_prop store id "accessibility-identifier" with
            | Some name -> String.starts_with ~prefix:"calendar-day-" name | None -> false) (ids ())
           =find "calendar-day-2024-01-01");
        expect (label^": built-in temporal properties use the task repeat label")
          (not is_datetime || List.exists (fun id -> Lui_store.string_prop store id "text"=Some (I18n.t "property.repeat/task")) (ids ()));
        expect (label^": existing value determines the initial focused day")
          (match find "calendar-day-2024-01-31" with Some id -> Lui_store.bool_prop store id "autofocus" | None -> false);
        if is_datetime then begin
          expect (label^": datetime editing preserves its existing time")
            (match find "calendar-time-input" with Some id -> Lui_store.string_prop store id "text"=Some "13:45" | None -> false);
          Option.iter (fun id ->
            expect (label^": time commits on blur") (Lui_store.bool_prop store id "submit-on-blur");
            ignore (Lui_app.dispatch_event app (TextChanged(id,"25:75")));
            settle ();
            ignore (Lui_app.dispatch_event app (Submit id));settle ();
            expect (Printf.sprintf "%s: invalid time must not write or dismiss (writes=%d, open=%b)"
              label (List.length !writes) (Option.is_some (find "calendar-month")))
              (!writes=[] && Option.is_some (find "calendar-month"));
            ignore (Lui_app.dispatch_event app (TextChanged(id,"09:20")));
            settle ();
            ignore (Lui_app.dispatch_event app (Submit id));settle ();
            if entry="cell" then (!refresh_cell ();settle ());
            expect (label^": refreshing a property row must retain its active calendar")
              (Option.is_some (find "calendar-time-input"));
            if entry="cell" then
              List.iter (fun popup ->
                Option.iter (fun anchor ->
                  expect (label^": retained popup must still resolve its refreshed anchor")
                    (Option.is_some (find anchor)))
                  (Lui_store.string_prop store popup "anchor-target"))
                (List.filter (fun id -> Lui_store.kind store id="popover") (ids ()));
            ignore (Lui_app.dispatch_event app (Submit id));settle ()) (find "calendar-time-input")
        end;
        Option.iter (fun id -> ignore (Lui_app.dispatch_event app (Press id));settle ())
          (find "calendar-day-2024-02-01");
        let values=List.filter_map (function
          | [_;W.Array [W.Array [W.Keyword op;W.Array args]];_] ->
              expect (label^": selected owners must share one batch write")
                (op="batch-set-property");
              expect (label^": the batch retains all selected owners")
                (match args with W.List owners::_ ->
                  owners=(if entry="dialog" then [W.Uuid "date-owner";W.Uuid "date-other"]
                    else [W.Uuid "date-owner"]) | _ -> false);
              (match args with _::W.Keyword id::value::_ when id=ident -> Some value | _ -> None)
          | _ -> None) (List.rev !writes) in
        expect (label^": activating a calendar date writes its property") (values<>[]);
        expect (label^": changes must not submit twice") (List.length values=(if is_datetime then 2 else 1));
        if is_datetime then begin
          expect (label^": datetime selection must not resolve a journal reference") (!journal_days=[]);
          expect (label^": time and day changes preserve datetime storage")
            (match List.rev values with
             | W.Float ms::_ -> let f=Ui_services.time_local_fields ms in
                 f.year=2024 && f.month=2 && f.day=1 && f.hours=9 && f.minutes=20
             | _ -> false);
          expect (label^": datetime remains open after changing its value") (Option.is_some (find "calendar-month"))
        end else begin
          expect (label^": date selection resolves the chosen journal day") (!journal_days=[20240201]);
          expect (label^": date storage remains a journal entity reference") (values=[W.Int 902]);
          expect (label^": date selection closes its picker") (find "calendar-month"=None)
        end))
      ["dialog",true;"dialog",false;"cell",true;"cell",false]);
  List.iter prerr_endline (List.rev !failures);
  check "Native property calendar entry, time and persistence contract" (!failures=[]);
  print_endline "native property calendar entry, time and persistence contract: OK")

let () = with_test_entry (fun () ->
  let store=Lui_store.create () and values=ref [] in
  let initial=Dates.make ~year:2024 ~month:1 ~day:31 ~hours:13 ~minutes:45 () in
  let backend={backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch;true)} in
  let app=Lui_app.create backend () (fun () () -> ()) (fun _ _ _ ->
    Ui_components.calendar ~week_starts_on:0 ~month_label:I18n.calendar_month_label ~day_label:I18n.calendar_day_label ~initial ~datetime:true ~translate:I18n.t
      ~on_pick:(fun value -> values:=value::!values) ()) in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
    ignore (Lui_app.start app);ignore (Lui_app.flush app);
    let find name=List.find (fun id -> Lui_store.string_prop store id "accessibility-identifier"=Some name)
      (Lui_store.preorder store) in
    let send event=ignore (Lui_app.dispatch_event app event);ignore (Lui_app.flush app) in
    let field=find "calendar-date-input" in
    let submit source=send (TextChanged(field,source));send (Submit field) in
    submit "";submit "2024-02-31";
    check "Invalid calendar text must not write a datetime" (!values=[]);
    submit "2024-02-01T16:40:00";
    check "Natural datetime entry must preserve its typed time"
      (match !values with [ms] -> let f=Dates.fields ms in
         f.year=2024 && f.month=2 && f.day=1 && f.hours=16 && f.minutes=40 | _ -> false);
    submit "2024-02-02";
    check "Natural date entry in a datetime picker uses parsed midnight"
      (match !values with ms::_ -> let f=Dates.fields ms in f.day=2 && f.hours=0 && f.minutes=0 | _ -> false);
    let before=Dates.fields (Dates.date_now ()) in
    send (Press (find "calendar-current-time"));
    let after=Dates.fields (Dates.date_now ()) in
    check "Current time must use the new clock value and retain the selected day"
      (match !values with ms::_ -> let f=Dates.fields ms in
        f.year=2024 && f.month=2 && f.day=2
        && List.mem (f.hours,f.minutes) [before.hours,before.minutes;after.hours,after.minutes] | _ -> false));
  print_endline "native calendar natural datetime and current time: OK")

let () = with_test_entry (fun () ->
  let module A=Lui_window.Assembly in
  let module W=Lui_window in
  let previous_worker = !Runtime.worker and previous_model = !Runtime.read_model
  and previous_flush = !Runtime.app_flush in
  let failures=ref [] in
  let expect message value=if not value then failures:=message::!failures in
  let map pairs=Wire.Map (List.map (fun (key,value) -> Wire.Keyword key,value) pairs) in
  let tagged value=Wire.Tagged("datascript/Entity",value) in
  let ref_id id=tagged (map ["db/id",Wire.Int id]) in
  let choice id ident title=tagged (map ["db/id",Wire.Int id;"db/ident",Wire.Keyword ident;
    "block/title",Wire.String title]) in
  let done_choice title=map ["db/id",Wire.Int 501;"block/title",Wire.String title;
    "logseq.property/choice-checkbox-state",Wire.Bool true] in
  let units=[choice 1 "logseq.property.repeat/recur-unit.day" "Day";
    choice 2 "logseq.property.repeat/recur-unit.week" "Week";
    choice 6 "logseq.property.repeat/recur-unit.minute" "Minute";
    choice 7 "logseq.property.repeat/recur-unit.hour" "Hour"] in
  let types=[choice 8 "logseq.property.repeat/repeat-type.dotted-plus" "After completion";
    choice 3 "logseq.property.repeat/repeat-type.plus" "After today";
    choice 4 "logseq.property.repeat/repeat-type.double-plus" "After completion"] in
  let status=map ["db/id",Wire.Int 5;"db/ident",Wire.Keyword "logseq.property/status";
    "block/title",Wire.String "Status"] in
  let properties=List.init 40 (fun index -> map ["db/id",Wire.Int (55+index);
    "db/ident",Wire.Keyword ("user.property/approval-"^string_of_int index);
    "block/title",Wire.String ("Approval "^string_of_int index);
    "property/closed-values",Wire.List [done_choice ("Approved "^string_of_int index);map ["db/id",Wire.Int 502]]]) in
  let current_unit=ref 2 and current_frequency=ref 7 and current_when=ref 55
  and current_type=ref 3 and current_repeated=ref true and writes=ref [] in
  let block ()=tagged (map ["db/id",Wire.Int 100;
    "logseq.property.repeat/repeated?",Wire.Int 195;
    "logseq.property.repeat/recur-frequency",Wire.Int 196;
    "logseq.property.repeat/recur-unit",Wire.Int !current_unit;
    "logseq.property.repeat/repeat-type",Wire.Int !current_type;
    "logseq.property.repeat/checked-property",Wire.Int !current_when]) in
  let scalar id value=map ["db/id",Wire.Int id;"logseq.property/value",value] in
  let display_block ()=map ["db/id",Wire.Int 100;
    "logseq.property.repeat/repeated?",scalar 195 (Wire.Bool !current_repeated);
    "logseq.property.repeat/recur-frequency",scalar 196 (Wire.Int !current_frequency);
    "logseq.property.repeat/recur-unit",ref_id !current_unit;
    "logseq.property.repeat/checked-property",ref_id !current_when]
    |> function Wire.Map pairs -> Wire.Map (pairs @
      [Wire.Keyword "logseq.property.repeat/repeat-type",
       (if !current_type=0 then tagged (map ["db/id",Wire.Int 11;
          "db/ident",Wire.Keyword "logseq.property/empty-placeholder"])
        else ref_id !current_type)]) | _ -> assert false in
  Runtime.worker:=Some {Worker_client.invoke_fn=(fun method_ args ->
    Js.Promise.resolve (match method_,args with
      | "thread-api/entity",[_;Wire.List [Wire.Keyword "block/uuid";_]] -> block ()
      | "thread-api/get-blocks",[_;Wire.Array [request]] ->
          Wire.Array [map ["id",Option.get (Properties_data.getf request "id");"block",display_block ()]]
      | "thread-api/entity",[_;Wire.List [Wire.Keyword "db/ident";Wire.Keyword "logseq.property/status"]] -> tagged status
      | "thread-api/entity",_ -> tagged (map ["db/id",Wire.Int 101])
      | "thread-api/get-property-closed-values",[_;Wire.Keyword "logseq.property.repeat/recur-unit"] -> Wire.List units
      | "thread-api/get-property-closed-values",[_;Wire.Keyword "logseq.property.repeat/repeat-type"] -> Wire.List types
      | "thread-api/get-property-closed-values",[_;Wire.Keyword "logseq.property/status"] -> Wire.List [done_choice "Done"]
      | "thread-api/get-property-closed-values",[_;Wire.Int id] ->
          Wire.List [done_choice (if id=5 then "Done" else "Approved "^string_of_int (id-55))]
      | "thread-api/get-all-properties",_ -> Wire.List (status::properties)
      | "thread-api/apply-outliner-ops",[_;Wire.Array ops;_] ->
          writes:=args::!writes;
          List.iter (function
            | Wire.Array [Wire.Keyword "batch-set-property";
                Wire.Array [Wire.List [Wire.Uuid "repeat-owner"];
                  Wire.Keyword "logseq.property.repeat/repeated?";Wire.Bool b;Wire.Map []]] ->
                current_repeated:=b
            | Wire.Array [Wire.Keyword "set-block-property";Wire.Array [_;Wire.Keyword ident;value]] ->
                (match ident,value with
                 | "logseq.property.repeat/recur-frequency",Wire.Int n -> current_frequency:=n
                 | "logseq.property.repeat/recur-unit",Wire.Int n -> current_unit:=n
                 | "logseq.property.repeat/repeat-type",Wire.Int n -> current_type:=n
                 | "logseq.property.repeat/checked-property",Wire.Int n -> current_when:=n
                 | _ -> ())
            | Wire.Array [Wire.Keyword "remove-block-property";Wire.Array [_;Wire.Keyword "logseq.property.repeat/repeat-type"]] ->
                current_type:=0
            | _ -> ()) ops;
          Wire.Nil
      | _ -> failwith ("Unexpected repeat fixture request: "^method_)));
    on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
  Runtime.read_model:=(fun () -> {Model.initial with repo=Some "repeat-fixture"});
  Fun.protect ~finally:(fun () -> Runtime.worker:=previous_worker;
    Runtime.read_model:=previous_model;Runtime.app_flush:=previous_flush) (fun () ->
    let ctx : Properties_value.ctx={owner_key="repeat-fixture";jump_owner=Jump_state.owner ~scope:"main" ~container:("repeat-fixture");block_uuid="repeat-owner";
      block_id=Some 100;refresh=(fun () -> ());is_page=false;class_schema=false} in
    let loaded=ref None in
    Properties_value.fetch_repeat ctx ~ident:"logseq.property/deadline" ~is_datetime:true
      (fun value -> loaded:=Some value);
    for _=1 to 12 do Host.drain () done;
    let initial=Option.get !loaded in
    expect "Repeat fields resolve stored scalar entities instead of displaying their IDs"
      (initial.repeated && initial.freq=7 && initial.unit_id=2 && initial.type_id=3 && initial.when_id=55);
    expect "The persisted checked property determines its completion caption"
      (initial.done_title="Approved 0");
    let date_units selected =
      current_unit:=selected;loaded:=None;
      Properties_value.fetch_repeat ctx ~ident:"user.property/date" ~is_datetime:false
        (fun value -> loaded:=Some value);
      for _=1 to 12 do Host.drain () done;
      List.map (fun value -> value.Properties_value.c_id) (Option.get !loaded).units in
    expect "Date repetition hides unselected sub-day units" (date_units 2=[1;2]);
    expect "Date repetition retains an already selected sub-day unit" (date_units 6=[1;2;6]);
    current_unit:=2;
    let surface=A.create ~layout:(module Lui_layout) ~scale_cell:(ref 1.)
      ~text:{measure=(fun _ text -> float_of_int (String.length text)*.7.,20.);
        text_ops=(fun _ _ _ _ -> []);hit_text=(fun _ _ ~lx:_ ~ly:_ ~lw:_ ~lh:_ -> 0);
        caret_ops=(fun _ _ ~lw:_ ~lh:_ -> {W.Ui.c_before=Fun.id;c_after=Fun.id;c_up=Fun.id;c_down=Fun.id;
          c_rect=(fun _ -> 0.,0.,20.)})}
      ~renderer:{Lui_host.name="repeat-picker-test";render=(fun _ -> Bytes.empty)} ~width:1000 ~height:900 () in
    Lui_host.set_reduced_motion (A.host surface) true;
    let rep_state=ref None in
    let app=Lui_app.create (A.backend surface (profile MacOS GenericHost)) () (fun () () -> ())
      (fun context _ _ ->
        let rep=Signal.state context.Lui_ui.ui_scheduler (Some initial) in
        rep_state:=Some rep;
        Lui_elements.column ~cross:`start
          [Properties_value.repeat_column ctx ~ident:"logseq.property/deadline" ~is_datetime:true ~rep]) in
    Runtime.app_flush:=(fun () -> ignore (Lui_app.flush app));
    Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
      ignore (Lui_app.start app);
      let store=A.store surface in
      let refresh ()=for _=1 to 8 do Host.drain ();ignore (Lui_app.flush app) done;
        ignore (A.store_changed surface);ignore (A.repaint surface) in
      let send event=ignore (Lui_app.dispatch_event app event);refresh () in
      let apply actions=List.iter (function W.Dispatch event -> ignore (Lui_app.dispatch_event app event) | _ -> ()) actions;refresh () in
      refresh ();
      let ids ()=Lui_store.preorder store in
      let has_class id cls=List.mem cls (String.split_on_char ' '
        (Option.value (Lui_store.string_prop store id "style-class") ~default:"")) in
      let triggers ()=List.filter (fun id -> has_class id "ls-rep-trigger") (ids ()) in
      let get ()=Option.get (Signal.get_state (Option.get !rep_state)) in
      let frequency=List.find (fun id -> has_class id "ls-rep-num") (ids ()) in
      let panel=List.find (fun id -> has_class id "ls-repeat-col") (ids ()) in
      let rect id=W.Rects.get (A.rects surface) id in
      List.iter (fun trigger -> expect "Repeat triggers must fit inside the padded 256-point column"
        ((rect trigger).x+.(rect trigger).w<=(rect panel).x+.(rect panel).w-.16.+.0.1)) (triggers ());
      let next=List.nth (triggers ()) 1 and when_trigger=List.nth (triggers ()) 2 in
      expect "Next date retains property-cell padding and intrinsic text height"
        ((rect next).h=30. && Lui_store.int_prop store next "padding-horizontal"=Some 8
         && Lui_store.int_prop store next "padding-vertical"=Some 4);
      expect "When follows the complete Next date property cell"
        ((rect when_trigger).y-.(rect next).y=74.);
      expect "Repeat frequency commits on blur" (Lui_store.bool_prop store frequency "submit-on-blur");
      send (TextChanged(frequency,"12"));
      expect "Typing repeat frequency must not transact before commit" (!writes=[]);
      send (Submit frequency);
      expect "Committed repeat frequency updates retained view state" ((get ()).freq=12);
      let write_count=List.length !writes in
      send (Submit frequency);
      expect "Enter followed by blur must not save repeat frequency twice" (List.length !writes=write_count);
      send (TextChanged(frequency,"0"));send (Submit frequency);
      expect "Invalid repeat frequency restores its last committed value"
        ((get ()).freq=12 && Lui_store.string_prop store frequency "text"=Some "12");
      let unit=List.nth (triggers ()) 0 in
      send (Press unit);
      let items ()=List.filter (fun id -> Lui_store.kind store id="menu-item") (ids ()) in
      expect "The current repeat unit has a selected menu marker"
        (List.exists (fun id -> Lui_store.string_prop store id "text"=Some "Week"
          && Lui_store.bool_prop store id "selected") (items ()));
      apply (A.handle surface (W.Input.Key_down(W.Input.Arrow_up,W.Input.mods_none,false)));
      apply (A.handle surface (W.Input.Key_down(W.Input.Return,W.Input.mods_none,false)));
      expect "Repeat unit keyboard selection updates the trigger and state"
        ((get ()).unit_id=1 && Lui_store.string_prop store unit "text"=Some "Day" && items ()=[]);
      let when_=List.nth (triggers ()) 2 in
      send (Press when_);
      let menus=List.filter (fun id -> List.mem (Lui_store.kind store id) ["dropdown-menu";"popover"]
        && Lui_store.parent store id<>None) (ids ()) in
      expect "Long repeat menus must have a bounded scrolling viewport"
        (menus<>[] && List.exists (fun id -> (rect id).h<=288.1 && Lui_store.int_prop store id "max-height"=Some 288) menus);
      Option.iter (fun id -> send (Press id)) (List.find_opt (fun id ->
        Lui_store.string_prop store id "text"=Some "Status") (items ()));
      expect "Changing the checked property updates both its label and completion caption"
        ((get ()).when_id=5 && (get ()).done_title="Done" && Lui_store.string_prop store when_ "text"=Some "Status");
      let choose_when title =
        send (Press when_);
        Option.iter (fun id -> send (Press id)) (List.find_opt (fun id ->
          Lui_store.string_prop store id "text"=Some title) (items ())) in
      choose_when "Approval 1";choose_when "Approval 2";
      expect "Rapid checked-property changes use the latest supplied completion choice"
        ((get ()).when_id=57 && (get ()).done_title="Approved 2");
      expect "Repeat changes retain the frequency input node" (Lui_store.mem store frequency);
      let next=List.nth (triggers ()) 1 in
      let field ()=List.find_opt (fun id ->
        Lui_store.string_prop store id "placeholder"=Some "Set Repeating type") (ids ()) in
      let rows ()=List.filter (fun id -> Lui_store.kind store id="list-item") (ids ()) in
      let contains_text id title=List.exists (fun child ->
        Lui_store.string_prop store child "text"=Some title) (Lui_store.preorder ~root:id store) in
      let choose title=Option.iter (fun id -> send (Press id))
        (List.find_opt (fun id -> contains_text id title) (rows ())) in
      let open_type ()=
        let r=rect next in
        let x=r.x+.r.w/.2. and y=r.y+.r.h/.2. in
        apply (A.handle surface (W.Input.Button_down(x,y,W.Input.Left,1,W.Input.mods_none)));
        apply (A.handle surface (W.Input.Button_up(x,y,W.Input.Left,W.Input.mods_none)));
        field () in
      (match open_type () with
       | None ->
           expect "Next date must use the searchable property-value chooser" false;
           send (Press next)
       | Some input ->
           expect "The repeat-type chooser focuses its search field"
             (W.Ui.focused (A.ui surface)=input);
           expect "A repeat-type chooser exposes its choices and Clear"
             (List.length (rows ())=4);
           let selected_row=List.find (fun id -> contains_text id "Advance from scheduled") (rows ()) in
           let selected_nodes=Lui_store.preorder ~root:selected_row store in
           let selected_text=List.find (fun id ->
             Lui_store.string_prop store id "text"=Some "Advance from scheduled") selected_nodes in
           let selected_check=List.find (fun id -> Lui_store.kind store id="icon") selected_nodes in
           expect "Compact selected choices do not add a gap before the trailing check"
             (abs_float ((rect selected_check).x-.((rect selected_text).x+.(rect selected_text).w))<0.01);
           let popup=List.find (fun id -> has_class id "ls-property-select-popup") (ids ()) in
           expect "The repeat-type chooser uses a bounded dialog surface"
             (Lui_store.string_prop store popup "role"=Some "dialog"
              && (rect popup).h<=900. && (rect popup).w<=1000.);
           let write_count=List.length !writes in
           send (TextChanged(input,"zzzz no rule"));
           expect "Closed choices cannot create an arbitrary option or show an empty-result label"
             (rows ()=[] && not (List.exists (fun id -> contains_text id (I18n.t "search/no-result")) (ids ())));
           expect "Searching repeat types must not transact" (List.length !writes=write_count);
           send (TextChanged(input,"skip"));
           expect "Repeat-type search filters the supplied closed values" (List.length (rows ())=1);
           apply (A.handle surface (W.Input.Key_down(W.Input.Return,W.Input.mods_none,false)));
           expect "Enter saves the matching repeat type and retains the outer input"
             ((get ()).type_id=4 && field ()=None && Lui_store.mem store frequency);
           expect "Closing a repeat-type chooser restores focus to its trigger"
             (W.Ui.focused (A.ui surface)=next);
           ignore (open_type ());choose (I18n.t "property/clear-value");
           expect "Clear removes the stored repeat type and displays Empty"
             ((get ()).type_id=0 && !current_type=0
              && Lui_store.string_prop store next "text"=Some (I18n.t "ui/empty"));
           loaded:=None;
           Properties_value.fetch_repeat ctx ~ident:"logseq.property/deadline" ~is_datetime:true
             (fun value -> loaded:=Some value);
           for _=1 to 12 do Host.drain () done;
           expect "Reopening after Clear reads the missing repeat type" ((Option.get !loaded).type_id=0);
           (match open_type () with
            | None -> expect "The repeat-type chooser reopens after Clear" false
            | Some input ->
                expect "An empty repeat type has no redundant Clear action"
                  (List.length (rows ())=3);
                apply (A.handle surface (W.Input.Key_down(W.Input.Escape,W.Input.mods_none,false)));
                expect "Escape closes only the chooser and restores trigger focus"
                  (field ()=None && Lui_store.mem store next && W.Ui.focused (A.ui surface)=next);
                ignore input));
      loaded:=None;
      Properties_value.fetch_repeat ctx ~ident:"logseq.property/deadline" ~is_datetime:true
        (fun value -> loaded:=Some value);
      for _=1 to 12 do Host.drain () done;
      let reopened=Option.get !loaded in
      expect "Reopening repeat settings reads committed values through stored value entities"
        (reopened.freq=12 && reopened.unit_id=1 && reopened.when_id=57
         && reopened.type_id=0 && reopened.done_title="Approved 2" && reopened.repeated)));

  List.iter prerr_endline (List.rev !failures);
  check "Native repeat persistence, layout and keyboard selection" (!failures=[]);
  print_endline "native repeat persistence, layout and keyboard selection: OK")

let () = with_test_entry (fun () ->
  let previous_mode = !Theme_vars.mode and previous_accent = !Theme_vars.accent in
  let previous_flush = !Runtime.app_flush in
  Fun.protect ~finally:(fun () ->
    Runtime.app_flush := previous_flush;
    Theme_vars.set_accent previous_accent;
    Theme_vars.set_dark (previous_mode = Lui_theme.Dark)) (fun () ->
    List.iter (fun compact ->
      let store = Lui_store.create () in
      let backend = {backend_profile=profile MacOS GenericHost;
        apply_batch=(fun batch -> Lui_store.apply_batch store batch;true)} in
      let app = Lui_app.create backend () (fun () () -> ()) (fun _ _ _ ->
        Properties_select.view ~compact ~placeholder:"Appearance fixture"
          [Properties_select.item "Alpha" ignore;Properties_select.item "Beta" ignore]) in
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        ignore (Lui_app.start app);ignore (Lui_app.flush app);
        Runtime.app_flush := (fun () -> ignore (Lui_app.flush app));
        let rows = List.filter (fun id -> Lui_store.kind store id="list-item") (Lui_store.preorder store) in
        let first = List.nth rows 0 and second = List.nth rows 1 in
        List.iter (fun (mode,accent) ->
          let snapshot = Ui_theme.snapshot mode in
          Theme_vars.install_snapshot (Yojson.Safe.to_string (`Assoc
            ["mode",`String (if mode=Ui_theme.Dark then "dark" else "light");
             "vars",`Assoc (List.map (fun (key,value) -> key,`String value) snapshot.vars)]));
          Theme_vars.set_dark (mode=Ui_theme.Dark);Theme_vars.set_accent accent;
          List.iter (fun scale ->
            let layout = Lui_layout.create () in
            Lui_layout.sync ~scale ~width:(400.*.scale) ~height:(500.*.scale) layout store;
            let scene = Lui_scene.create
              ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:1 ~h:1)
              ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:1 ~h:1) in
            let ink = ref [] in
            let paint hovered =
              ink:=[];
              Lui_paint.paint
                {Lui_paint.default_hooks with layout=Lui_layout.layout_hook layout;
                 color_of=Theme_vars.color_of;
                 state_of=(fun id -> {Lui_paint.state_neutral with hovered=id=hovered});
                 text_ops=(fun _ _ color value -> ink:=(value,color)::!ink;[])}
                store scene ~width:(int_of_float (400.*.scale)) ~height:(int_of_float (500.*.scale))
                ~scale ~clear:(Lui_scene.color 255 255 255 255) in
            let color value = match Theme_vars.color_of value with
              | Some color -> color
              | None -> failwith (Printf.sprintf "Unresolved selector color %s (%s, %s)"
                  value accent (Option.value (Theme_vars.resolve_value value) ~default:"unbound")) in
            let highlighted_ink = color
              (if accent="" || accent="none" then "hsl(var(--popover-foreground))"
               else "var(--ls-secondary-text-color)") in
            paint 0;
            check "Native highlighted property results use the reference secondary foreground"
              (List.assoc_opt "Alpha" !ink=Some highlighted_ink);
            check "Native inactive property results use the reference foreground opacity"
              (List.assoc_opt "Beta" !ink=Some (color "hsl(var(--popover-foreground) / 0.75)"));
            let region = Option.get (Lui_layout.rect layout first) in
            check "Native keyboard highlight paints the active theme surface"
              (List.exists (function Lui_scene.Fill fill -> fill.frect=region
                && fill.fcolor=color "var(--lx-gray-04, var(--ls-menu-hover-color, hsl(var(--secondary))))"
                | _ -> false) scene.ops);
            paint second;
            check "Native hovered property results use the reference secondary foreground"
              (List.assoc_opt "Beta" !ink=Some highlighted_ink)) [1.;2.])
          (List.concat_map (fun accent -> [Ui_theme.Light,accent;Ui_theme.Dark,accent]) Ui_theme_css.accents)))
      [false;true]);
  print_endline "native property result theme and highlight paint: OK")

let () = with_test_entry (fun () ->
  Platform_native.load_state ();
  let previous_language=Hashtbl.find_opt Platform_native.ls "preferred-language"
  and previous_dictionary=Hashtbl.find_opt I18n.locale_tbls "zh-CN" in
  Fun.protect ~finally:(fun () ->
    (match previous_language with
     | Some value -> Hashtbl.replace Platform_native.ls "preferred-language" value
     | None -> Hashtbl.remove Platform_native.ls "preferred-language");
    (match previous_dictionary with
     | Some value -> Hashtbl.replace I18n.locale_tbls "zh-CN" value
     | None -> Hashtbl.remove I18n.locale_tbls "zh-CN")) (fun () ->
    let dictionary=Hashtbl.create 4 in
    List.iter (fun (key,value) -> Hashtbl.add dictionary key value)
      ["header/more","Translated More";
       "page/not-found-title","Translated Not Found";
       "settings.sync-server/url","Translated Sync server"];
    Hashtbl.replace I18n.locale_tbls "zh-CN" (Some dictionary);
    Hashtbl.replace Platform_native.ls "preferred-language" "\"zh-CN\"";
    let store=Lui_store.create () in
    let backend={backend_profile=profile MacOS GenericHost;
      apply_batch=(fun batch -> Lui_store.apply_batch store batch;true)} in
    let app=Lui_app.create backend Model.initial (fun model () -> model)
      (fun _ model _ -> Lui_elements.column
        [Chrome.dots_btn;Chrome.not_found_page;Settings_url_view.sync_body model]) in
    Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
      ignore (Lui_app.start app);ignore (Lui_app.flush app);
      let ids=Lui_store.preorder store in
      List.iter (fun (property,value) ->
        check ("Native retained view resolves late locale: " ^ value)
          (List.exists (fun id -> Lui_store.string_prop store id property=Some value) ids))
        ["accessibility-label","Translated More";
         "text","Translated Not Found";"text","Translated Sync server"]));
  print_endline "native late locale view construction: OK")


let () = with_test_entry (fun () ->
  let previous_model = !Runtime.read_model
  and previous_graphs = !Graphs_ops.remote_cache and previous_refresh = !Graphs_ops.on_repos_changed in
  let previous_token=Hashtbl.find_opt Platform_native.ls "id-token"
  and previous_language=Hashtbl.find_opt Platform_native.ls "preferred-language"
  and previous_metadata=Hashtbl.find_opt Platform_native.ls Graphs_meta.key in
  let restore key = function Some value -> Hashtbl.replace Platform_native.ls key value
    | None -> Hashtbl.remove Platform_native.ls key in
  let model={Model.initial with phase=Model.Ready;route=Model.All_graphs;
    repo=Some "logseq_db_First";repos=["logseq_db_First";"logseq_db_Second"]} in
  Runtime.read_model:=(fun () -> model);
  Graphs_ops.remote_cache:=None;Hashtbl.remove Platform_native.ls "id-token";
  Hashtbl.replace Platform_native.ls "preferred-language" "\"en\"";
  List.iter (fun repo -> Graphs_meta.upsert repo [Wire.kw "created-at", Wire.Int 0]) model.repos;
  let store=Lui_store.create () in
  let backend={backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch;true)} in
  let app=Lui_app.create backend model (fun current () -> current) (fun _ ms _ ->
    Ui_components.overlay_typography
      (Lui_elements.column ~foreground:"hsl(var(--foreground))" [Graphs_view.view ms])) in
  Fun.protect ~finally:(fun () ->
    ignore (Lui_app.dispose app);Runtime.read_model:=previous_model;
    Graphs_ops.remote_cache:=previous_graphs;
    Graphs_ops.on_repos_changed:=previous_refresh;
    restore "id-token" previous_token;restore "preferred-language" previous_language;
    restore Graphs_meta.key previous_metadata;
    Theme_vars.set_dark false;Theme_vars.set_accent "logseq") (fun () ->
    ignore (Lui_app.start app);ignore (Lui_app.flush app);
    let ids=Lui_store.preorder store in
    let text label=List.find (fun id -> Lui_store.string_prop store id "text"=Some label) ids in
    let title=text (I18n.t "graph/all-graphs") and first=text "First" and second=text "Second" in
    let timestamp=List.find (fun id -> match Lui_store.string_prop store id "text" with
      | Some value -> String.starts_with ~prefix:"Last opened at:" value | None -> false) ids in
    let failures=ref [] in
    let expect message condition=if not condition then failures:=message::!failures in
    let layout=Lui_layout.create () in
    List.iter (fun (mode,name) ->
      let snapshot=Ui_theme.snapshot mode in
      Theme_vars.install_snapshot (Yojson.Safe.to_string (`Assoc
        ["mode",`String name;"vars",`Assoc (List.map (fun (k,v) -> k,`String v) snapshot.vars)]));
      Theme_vars.set_dark (mode=Ui_theme.Dark);
      List.iter (fun accent ->
        Theme_vars.set_accent accent;
        List.iter (fun scale ->
          let scene=Lui_scene.create
            ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:1 ~h:1)
            ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:1 ~h:1) in
          let engine=Text_engine.create ~scene:(fun () -> scene) ~scale:(fun () -> scale)
            ~store:(fun () -> store) in
          Lui_layout.sync ~scale ~width:(1280.*.scale) ~height:(720.*.scale)
            ~measure:(fun id text width _ -> Some (Text_engine.measure_text
              ~width:(Host_interaction.measure_width width) engine id text)) layout store;
          let inks=Hashtbl.create 8 in
          Lui_paint.paint {Lui_paint.default_hooks with color_of=Theme_vars.color_of;
            layout=Lui_layout.layout_hook layout;
            text_ops=(fun id _ color _ -> Hashtbl.replace inks id color;[])}
            store scene ~width:(int_of_float (1280.*.scale)) ~height:(int_of_float (720.*.scale))
            ~scale ~clear:(Lui_scene.color 0 0 0 0);
          let context=Printf.sprintf "%s/%s/%g" name accent scale in
          List.iter (fun (id,size) ->
            expect ("Graph text size differs from the reference: "^context)
              (abs_float (Lui_text.size (Text_engine.font_of store id)-.size)<0.01))
            [title,36.;first,16.;timestamp,12.8];
          List.iter (fun (id,token) ->
            expect ("Graph text loses its theme color: "^context)
              (Hashtbl.find_opt inks id=Theme_vars.color_of token))
            [title,"var(--lx-gray-12, var(--ls-title-text-color, hsl(var(--foreground))))";
             first,"var(--lx-accent-11)";timestamp,"hsl(var(--muted-foreground))"];
          if mode=Ui_theme.Dark && accent="logseq" then
            expect ("Classic dark graph titles differ from the reference: "^context)
              (Hashtbl.find_opt inks title=Some (Lui_scene.color 223 223 223 255));
          let title_rect=Option.get (Lui_layout.rect layout title)
          and first_rect=Option.get (Lui_layout.rect layout first)
          and second_rect=Option.get (Lui_layout.rect layout second) in
          expect ("Graph title line height differs from the reference: "^context)
            (abs_float (title_rect.h-.54.*.scale)<0.01);
          expect ("Graph rows lose their reference pitch: "^context)
            (abs_float (second_rect.y-.first_rect.y-.56.*.scale)<0.01)) [1.;2.])
        ["logseq";"blue"]) [Ui_theme.Light,"light";Ui_theme.Dark,"dark"];
    List.iter prerr_endline (List.rev !failures);
    check "Native graph page typography, colors and spacing" (!failures=[]);
    print_endline "native graph page theme typography and spacing: OK"))

let () = with_test_entry (fun () ->
  let local = "logseq_db_Local" and downloaded = "logseq_db_Downloaded" in
  let model = {Model.initial with route = Model.All_graphs; repos = [local; downloaded]} in
  let previous_model = !Runtime.read_model and previous_worker = !Runtime.worker
  and previous_transfer = !Graphs_ops.active_transfer
  and previous_transfer_state = !Graphs_ops.transfer_state
  and previous_metadata = Graphs_meta.read () in
  let opened = ref [] in
  let store = Lui_store.create () in
  let backend = {backend_profile = profile MacOS GenericHost;
    apply_batch = (fun batch -> Lui_store.apply_batch store batch; true)} in
  let app = Lui_app.create backend model (fun current () -> current) (fun _ models _ ->
    Lui_elements.column
      [ Graphs_view.graph_row local models;
        Graphs_view.remote_row models
          ({name = "Downloaded"; uuid = "downloaded"; role = "manager";
            ready = true; e2ee = false; schema_version = None; created_at = None}, None) ]) in
  Fun.protect ~finally:(fun () ->
    ignore (Lui_app.dispose app);
    Runtime.read_model := previous_model;
    Runtime.worker := previous_worker;
    Graphs_ops.active_transfer := previous_transfer;
    Graphs_ops.transfer_state := previous_transfer_state;
    Graphs_meta.write previous_metadata) (fun () ->
    Runtime.read_model := (fun () -> model);
    Runtime.worker := Some {Worker_client.invoke_fn = (fun name args ->
      (match name, args with
       | "thread-api/create-or-open-db", [Wire.String repo; _] -> opened := repo :: !opened
       | _ -> ());
      Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()));
      on_message = (fun _ _ -> ());
      dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
    Graphs_ops.transfer_state := None;
    Graphs_ops.set_transfer None;
    ignore (Lui_app.start app);
    ignore (Lui_app.flush app);
    let press label =
      let id = List.find (fun id -> Lui_store.string_prop store id "text" = Some label)
        (Lui_store.preorder store) in
      ignore (Lui_app.dispatch_event app (Press id));
      ignore (Lui_app.flush app);
      Host.drain () in
    let snapshot, finish_snapshot, _ = Js.Promise.pending () in
    ignore (Graphs_ops.with_transfer (Graphs_ops.Downloading "pending")
      ~on_error:raise (fun () -> snapshot));
    press "Local";
    press "Downloaded";
    check "All Graphs opens local copies while a different cloud graph downloads"
      (List.rev !opened = [local; downloaded]);
    finish_snapshot ();
    Host.drain ();
    press "Local";
    press "Downloaded";
    check "All Graphs can still open local copies once the download finishes"
      (List.rev !opened = [local; downloaded; local; downloaded])))


let () = with_test_entry (fun () ->
  let previous_state = !Dialogs_state.st
  and previous_focus = !Dialogs_state.focus_returns
  and previous_flush = !Runtime.app_flush in
  Dialogs_state.st := None;
  Dialogs_state.focus_returns := [];
  let store = Lui_store.create () in
  let backend =
    { backend_profile = profile MacOS GenericHost
    ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) }
  in
  let app = Lui_app.create backend Model.initial (fun model () -> model)
      (fun _ model _ -> Dialogs_view.render model) in
  Fun.protect ~finally:(fun () ->
    ignore (Lui_app.dispose app);
    Dialogs_state.st := previous_state;
    Dialogs_state.focus_returns := previous_focus;
    Runtime.app_flush := previous_flush) (fun () ->
    let flush () = ignore (Lui_app.flush app) in
    Runtime.app_flush := flush;
    ignore (Lui_app.start app);
    let find prop value =
      List.find (fun id -> Lui_store.string_prop store id prop = Some value)
        (Lui_store.preorder store)
    in
    let dispatch event = ignore (Lui_app.dispatch_event app event); flush () in
    let submitted = ref None and navigated = ref None in
    let result, complete, _ = Js.Promise.pending () in
    let invalid = "Invalid fixture source" in
    let form : Dialogs_state.pdf_asset_form =
      { title = "Original"; source = "file:///original.pdf"
      ; pick_source = (fun _ -> ())
      ; create = (fun ~current:_ ~title ~source ->
          submitted := Some (title, source);
          if source = "/missing.pdf" then Js.Promise.resolve (Error invalid)
          else result)
      ; on_created = (fun uuid -> navigated := Some uuid) }
    in
    Dialogs_state.open_pdf_asset form;
    let title = find "accessibility-label" (I18n.t "asset/title-label") in
    let source = find "accessibility-label" (I18n.t "asset/external-url-label") in
    dispatch (TextChanged (title, "Edited PDF"));
    dispatch (TextChanged (source, "/missing.pdf"));
    dispatch (Submit source);
    ignore (find "text" invalid);
    dispatch (TextChanged (source, "/selected.pdf"));
    dispatch (Submit source);
    check "PDF asset retry submits the edited title and corrected source"
      (!submitted = Some ("Edited PDF", "/selected.pdf"));
    dispatch (Press (find "text" (I18n.t "ui/cancel")));
    let replacement = { form with title = "Replacement" } in
    Dialogs_state.open_pdf_asset replacement;
    complete (Ok (Some "saved-asset"));
    flush ();
    check "A dismissed PDF asset submission cannot close or navigate from its replacement"
      (!navigated = None
       && Option.exists (fun active -> active == replacement)
            (Dialogs_state.value ()).pdf_asset);
    print_endline "native PDF asset form retry and dismissal: OK"))

let () = with_test_entry (fun () ->
  let previous_model = !Runtime.read_model and previous_worker = !Runtime.worker
  and previous_folder = !Exporter.folder_sig in
  let model={Model.initial with repo=Some "logseq_db_TransferFixture";phase=Model.Ready} in
  Runtime.read_model:=(fun () -> model);Exporter.folder_sig:=None;
  Runtime.worker:=Some {Worker_client.invoke_fn=(fun name _ ->
    if name<>"thread-api/get-key-value" then failwith ("Unexpected transfer fixture request: "^name);
    Js.Promise.resolve Wire.Nil);on_message=(fun _ _ -> ());
    dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
  let store=Lui_store.create () in
  let backend={backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch;true)} in
  let app=Lui_app.create backend model (fun current () -> current) (fun _ ms _ ->
    Ui_components.overlay_typography
      (Lui_elements.column [Dialogs_view.dialog_view "export-graph" ms])) in
  Fun.protect ~finally:(fun () ->
    ignore (Lui_app.dispose app);Runtime.read_model:=previous_model;Runtime.worker:=previous_worker;
    Exporter.folder_sig:=previous_folder;Theme_vars.set_dark false;
    Theme_vars.set_accent "logseq";Theme_vars.set_var "--ls-page-title-size" "36px") (fun () ->
    check "Native translation replacement rejects an empty pattern"
      (try ignore (I18n.replace_all "text" ~pat:"" ~rep:"x");false
       with Invalid_argument _ -> true);
    let allocated=Gc.allocated_bytes () and started=Unix.gettimeofday () in
    ignore (Lui_app.start app);ignore (Lui_app.flush app);
    Printf.printf "native export retained mount: %.3f ms, %.0f bytes\n%!"
      ((Unix.gettimeofday ()-.started)*.1000.) (Gc.allocated_bytes ()-.allocated);
    let ids=Lui_store.preorder store in
    let text label=List.find (fun id -> Lui_store.string_prop store id "text"=Some (I18n.t label)) ids in
    let title=text "export/title" and action=text "export/sqlite-db"
    and description=text "export.backup/sqlite-desc" in
    let dialog=List.find (fun id -> Lui_store.kind store id="dialog") ids in
    let close=List.find (fun id -> Lui_store.string_prop store id "accessibility-label"=Some (I18n.t "ui/close")) ids in
    let failures=ref [] in
    let expect message condition=if not condition then failures:=message::!failures in
    let layout=Lui_layout.create () in
    List.iter (fun (mode,name) ->
      let snapshot=Ui_theme.snapshot mode in
      Theme_vars.install_snapshot (Yojson.Safe.to_string (`Assoc
        ["mode",`String name;"vars",`Assoc (List.map (fun (k,v) -> k,`String v) snapshot.vars)]));
      Theme_vars.set_dark (mode=Ui_theme.Dark);
      List.iter (fun accent ->
        Theme_vars.set_accent accent;
        List.iter (fun title_size ->
          Theme_vars.set_var "--ls-page-title-size" (Printf.sprintf "%gpx" title_size);
          List.iter (fun scale ->
            List.iter (fun (width,height) ->
              let context=Printf.sprintf "%s/%s/%g/%g/%gx%g" name accent title_size scale width height in
              let scene=Lui_scene.create
                ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:1 ~h:1)
                ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:1 ~h:1) in
              let engine=Text_engine.create ~scene:(fun () -> scene) ~scale:(fun () -> scale)
                ~store:(fun () -> store) in
              Lui_layout.sync ~scale ~width:(width*.scale) ~height:(height*.scale)
                ~measure:(fun id value width _ -> Some (Text_engine.measure_text
                  ~width:(Host_interaction.measure_width width) engine id value)) layout store;
              let inks=Hashtbl.create 8 in
              Lui_paint.paint {Lui_paint.default_hooks with color_of=Theme_vars.color_of;
                layout=Lui_layout.layout_hook layout;
                text_ops=(fun id _ color _ -> Hashtbl.replace inks id color;[])}
                store scene ~width:(int_of_float (width*.scale)) ~height:(int_of_float (height*.scale))
                ~scale ~clear:(Lui_scene.color 0 0 0 0);
              List.iter (fun (id,size,pitch) ->
                expect ("Transfer text typography differs from the reference: "^context)
                  (abs_float (Lui_text.size (Text_engine.font_of store id)-.size)<0.01
                   && Text_engine.line_height_of store id=Some pitch))
                [title,title_size,title_size*.1.5;action,16.,24.;description,14.,20.];
              List.iter (fun (id,token) ->
                expect ("Transfer text loses its theme color: "^context)
                  (Hashtbl.find_opt inks id=Theme_vars.color_of token))
                [title,"var(--lx-gray-12, var(--ls-title-text-color, hsl(var(--foreground))))";
                 action,"var(--lx-accent-11)";description,"var(--ls-primary-text-color)"];
              let card=Option.get (Lui_layout.rect layout dialog)
              and control=Option.get (Lui_layout.rect layout close) in
              expect ("Dialog close has a padded 32px target: "^context)
                (control.w = 32. *. scale && control.h = 32. *. scale);
              expect ("Dialog close keeps its vertical center: "^context)
                (abs_float (control.y +. control.h /. 2. -. card.y -. 25. *. scale)<0.6*.scale);
              expect ("Dialog close keeps its horizontal center: "^context)
                (abs_float (card.x +. card.w -. control.x -. control.w /. 2. -. 25. *. scale)<0.6*.scale))
              [1280.,720.;480.,400.]) [1.;2.]) [36.;42.]) ["logseq";"blue"])
      [Ui_theme.Light,"light";Ui_theme.Dark,"dark"];
    List.iter prerr_endline (List.rev !failures);
    check "Native export dialogs preserve shared typography, theme and close geometry" (!failures=[]);
    print_endline "native export dialog typography, theme and close geometry: OK"))


let () = with_test_entry (fun () ->
  let previous_host = !Host.host_op and previous_flush = !Runtime.app_flush
  and previous_width=Host.inner_width () and previous_height=Host.inner_height () in
  Host.set_window_size 1280. 1000.;
  let listener_count ()=List.length
    (Option.value (Hashtbl.find_opt Platform.window_listeners "resize") ~default:[]) in
  let listeners_before=listener_count () in
  let requests=Queue.create () in
  let store=Lui_store.create () in
  let backend={backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch;true)} in
  let app=Lui_app.create backend () (fun () () -> ()) (fun _ _ _ ->
    Ui_components.overlay_typography (Lui_elements.column
      ~foreground:"var(--lx-gray-12, var(--ls-primary-text-color, hsl(var(--foreground))))"
      [Importer.view ()])) in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app);Host.host_op:=previous_host;
    Runtime.app_flush:=previous_flush;Host.set_window_size previous_width previous_height;
    Theme_vars.set_dark false;Theme_vars.set_accent "logseq";
    check "Disposing Import releases its viewport subscription" (listener_count ()=listeners_before)) (fun () ->
    Runtime.app_flush:=(fun () -> ignore (Lui_app.flush app));
    Host.host_op:=(fun operation payload ->
      check "Import choices must use the shared file service" (operation="dom-op");
      let prefix="open-file-picker\n" in
      check "Import choices must request the native file picker" (String.starts_with ~prefix payload);
      Queue.push (Yojson.Safe.from_string (String.sub payload (String.length prefix)
        (String.length payload-String.length prefix))) requests);
    ignore (Lui_app.start app);ignore (Lui_app.flush app);
    let ids=Lui_store.preorder store and failures=ref [] in
    let expect message condition=if not condition then failures:=message::!failures in
    let find_text key=List.find (fun id -> Lui_store.string_prop store id "text"=Some (I18n.t key)) ids in
    let title=find_text "import/notes" and subtitle=find_text "onboarding.import-option/desc"
    and question=find_text "onboarding.import/title" and explanation=find_text "onboarding.import/desc"
    and description=find_text "onboarding.import/sqlite-desc" in
    let title_label=List.find (fun id -> Lui_store.string_prop store id "text"=Some "SQLite") ids in
    let choices=List.filter_map (fun name -> Option.map (fun id -> name,id)
      (List.find_opt (fun id -> Lui_store.string_prop store id "accessibility-identifier"=Some name) ids))
      ["import-sqlite-db";"import-sqlite-zip";"import-file-graph";"import-debug-transit";"import-db-edn"] in
    expect "All five Import choices must be shared pressable controls" (List.length choices=5);
    List.iter (fun (name,id) ->
      ignore (Lui_app.dispatch_event app (Press id));ignore (Lui_app.flush app);
      expect ("Import choice must open exactly one file picker: "^name) (Queue.length requests=1);
      if not (Queue.is_empty requests) then begin
        let payload=Queue.pop requests in
        let open Yojson.Safe.Util in
        expect "Only the graph-folder choice requests a directory"
          (member "directory" payload=(`Bool (name="import-file-graph")));
        let request=member "request" payload |> to_int in
        Platform.emit_event "files-picked" (Js.Json.JObject
          ["request",Js.Json.JNumber (float_of_int request);"files",Js.Json.JArray [||]]);Host.drain ();
        expect "Cancelling Import releases its native picker callback"
          (Hashtbl.length Browser_ui.pick_pending=0)
      end) choices;
    let layout=Lui_layout.create () in
    List.iter (fun (mode,name) ->
      let snapshot=Ui_theme.snapshot mode in
      Theme_vars.install_snapshot (Yojson.Safe.to_string (`Assoc
        ["mode",`String name;"vars",`Assoc (List.map (fun (k,v) -> k,`String v) snapshot.vars)]));
      Theme_vars.set_dark (mode=Ui_theme.Dark);
      List.iter (fun scale ->
        let scene=Lui_scene.create ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:1 ~h:1)
          ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:1 ~h:1) in
        let engine=Text_engine.create ~scene:(fun () -> scene) ~scale:(fun () -> scale) ~store:(fun () -> store) in
        List.iter (fun width ->
        Host.set_window_size width 1000.;Platform.emit_event "resize" (Js.Json.JObject []);
        ignore (Lui_app.flush app);
        expect "Import resize must retain every mounted control" (Lui_store.preorder store=ids);
        let desktop=width>=1024. and compact=width<768. in
        Lui_layout.sync ~scale ~width:(width*.scale) ~height:(1000.*.scale)
          ~measure:(fun id value width _ -> Some (Text_engine.measure_text
            ~width:(Host_interaction.measure_width width) engine id value)) layout store;
        let inks=Hashtbl.create 8 in
        Lui_paint.paint {Lui_paint.default_hooks with color_of=Theme_vars.color_of;
          layout=Lui_layout.layout_hook layout;text_ops=(fun id _ color _ -> Hashtbl.replace inks id color;[])}
          store scene ~width:(int_of_float (width*.scale)) ~height:(int_of_float (1000.*.scale))
          ~scale ~clear:(Lui_scene.color 0 0 0 0);
        List.iter (fun (id,size,line) ->
          expect ("Import text must retain reference typography: "^name)
            (abs_float (Lui_text.size (Text_engine.font_of store id)-.size)<0.01
             && (match Text_engine.line_height_of store id with
                 | Some actual -> abs_float (actual-.line)<0.01 | None -> false));
          expect ("Import text must inherit the theme body color: "^name)
            (Hashtbl.find_opt inks id=Theme_vars.color_of "var(--lx-gray-12, var(--ls-primary-text-color, hsl(var(--foreground))))"))
          [title,(if desktop then 36. else 30.),(if desktop then 50.4 else 42.);
           subtitle,(if desktop then 20. else 14.),(if desktop then 30. else 21.);
           question,(if desktop then 28. else 26.),(if desktop then 42. else 39.);
           explanation,(if desktop then 19. else 14.),(if desktop then 57. else 21.);
           title_label,18.,27.;description,11.,16.5];
        let previous_row=ref None in
        List.iter (fun (_,id) ->
          let r=Option.get (Lui_layout.rect layout id) in
          expect "Import options must have the same reference row height"
            (abs_float (r.h-.(if compact then 80. else 62.)*.scale)<0.1);
          Option.iter (fun y -> expect "Import options must retain responsive row spacing"
            (abs_float (r.y-.y-.(if compact then 90. else 80.)*.scale)<0.1)) !previous_row;
          previous_row:=Some r.y) choices)
          [1280.;600.;767.;768.;800.;1023.;1024.;1280.]) [1.;2.])
      [Ui_theme.Light,"light";Ui_theme.Dark,"dark"];
    List.iter prerr_endline (List.rev !failures);
    check "Native Import typography, theme and file-picker activation" (!failures=[]);
    print_endline "native Import shared typography, theme and file-picker activation: OK"))


let () = with_test_entry (fun () ->
  let previous_sidebar= !Sidebar_state.st_ref and previous_ms= !Sidebar_state.model_signal
  and previous_sources= !Editor_state.extra_sources and previous_repo= !Subs_state.current_repo
  and previous_loaded= !Sidebar_state.loaded_repo
  and previous_read= !Runtime.read_model and previous_send= !Runtime.app_send
  and previous_flush= !Runtime.app_flush in
  let window_listeners=Hashtbl.copy Platform.window_listeners
  and capture_listeners=Hashtbl.copy Platform.capture_listeners in
  Sidebar_state.st_ref:=None;Sidebar_state.model_signal:=None;
  Subs_state.current_repo:=Some "shortcut-help-test";
  Sidebar_state.loaded_repo:=Some "shortcut-help-test";
  let store=Lui_store.create () and registry=Lui_extension.registry () in
  Logseq_el.register_all registry;Logseq_katex.register registry;Logseq_editor.register registry;
  Logseq_codemirror.register registry;
  let backend={backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch;true)} in
  let initial={Model.initial with phase=Model.Ready;repo=Some "shortcut-help-test";
    help_open=true;right_sidebar_open=false} in
  let app=Lui_app.create_with_extensions backend registry initial Update.apply
    (fun _ ms _ -> Ui_components.overlay_typography
      (Lui_elements.column ~foreground:"foreground"
        [Right_sidebar_view.render ms;Chrome.help_area ms])) in
  Fun.protect ~finally:(fun () ->
    ignore (Lui_app.dispose app);Sidebar_state.st_ref:=previous_sidebar;
    Sidebar_state.model_signal:=previous_ms;Editor_state.extra_sources:=previous_sources;
    Subs_state.current_repo:=previous_repo;Sidebar_state.loaded_repo:=previous_loaded;
    Runtime.read_model:=previous_read;
    Runtime.app_send:=previous_send;Runtime.app_flush:=previous_flush;
    Hashtbl.clear Platform.window_listeners;
    Hashtbl.iter (Hashtbl.replace Platform.window_listeners) window_listeners;
    Hashtbl.clear Platform.capture_listeners;
    Hashtbl.iter (Hashtbl.replace Platform.capture_listeners) capture_listeners) (fun () ->
    Runtime.read_model:=(fun () -> Lui_app.model app);
    Runtime.app_send:=(fun action -> let changed=Lui_app.send app action in ignore (Lui_app.flush app);changed);
    Runtime.app_flush:=(fun () -> ignore (Lui_app.flush app));
    ignore (Lui_app.start app);ignore (Lui_app.flush app);
    let rec has_label id=Lui_store.string_prop store id "text"=Some (I18n.t "help.shortcuts/label")
      || List.exists has_label (Lui_store.child_ids store id) in
    let shortcut_entry ()=List.find (fun id -> Lui_store.bool_prop store id "press-enabled" && has_label id) (Lui_store.preorder store) in
    let send event=ignore (Lui_app.dispatch_event app event);ignore (Lui_app.flush app) in
    let trigger=Option.get (Lui_store.find_identifier store "help-menu-trigger") in
    check "Native floating Help must be a labelled standard button"
      (Lui_store.kind store trigger="button" &&
       Lui_store.string_prop store trigger "accessibility-label"=Some (I18n.t "help/toggle-menu"));
    let popup=List.find (fun id -> Lui_store.kind store id="popover") (Lui_store.preorder store) in
    check "Native Help menu must anchor to its live retained trigger"
      (Lui_store.string_prop store popup "anchor-target"=Some "help-menu-trigger");
    send (Press (shortcut_entry ()));
    check "Native Help shortcut action must open the dock and close its popup"
      ((Lui_app.model app).right_sidebar_open && not (Lui_app.model app).help_open);
    let ids=Lui_store.preorder store in
    check "Native shortcut help must include both real tables"
      (List.length (List.filter (fun id -> Lui_store.kind store id="table") ids)=2);
    check "Native shortcut help must include all six triggers and ten syntax examples"
      (List.length (List.filter (fun id -> Lui_store.kind store id="table-row") ids)=18);
    let search=List.find (fun id -> Lui_store.string_prop store id "placeholder"=Some (I18n.t "keymap/search-placeholder")) ids in
    let scrolls=List.filter (fun id -> Lui_store.kind store id="scroll") ids in
    check "The sidebar must own scrolling for its embedded keymap" (List.length scrolls=1);
    let sidebar_state = Option.get (Sidebar_state.current ()) in
    Runtime.signal_set sidebar_state.right_fraction 1.;
    let layout=Lui_layout.create () in
    List.iter (fun scale ->
      let scene=Lui_scene.create ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:1 ~h:1)
        ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:1 ~h:1) in
      let engine=Text_engine.create ~scene:(fun () -> scene) ~scale:(fun () -> scale) ~store:(fun () -> store) in
      Lui_layout.sync ~scale ~width:(512.*.scale) ~height:(720.*.scale)
        ~measure:(fun id value width _ -> Some (Text_engine.measure_text
          ~width:(Host_interaction.measure_width width) engine id value)) layout store;
      List.iter (fun width ->
        Runtime.signal_set sidebar_state.viewport_w width;
        ignore (Lui_app.flush app);
        Lui_layout.sync ~scale ~width:(width*.scale) ~height:(720.*.scale)
          ~measure:(fun id value offered _ -> Some (Text_engine.measure_text
            ~width:(Host_interaction.measure_width offered) engine id value)) layout store;
        List.iter (fun table ->
          let table_rect=Option.get (Lui_layout.rect layout table) in
          check (Printf.sprintf
            "Native reference tables must follow the resized sidebar content width (width=%.1f, scale=%.0f, actual=%.1f, expected=%.1f)"
            width scale table_rect.w ((width-.40.)*.scale))
            (abs_float (table_rect.w-.(width-.40.)*.scale)<0.1);
          let rows=Lui_store.child_ids store table in
          let header=List.hd rows in
          let columns=List.map (fun cell -> Option.get (Lui_layout.rect layout cell))
            (Lui_store.child_ids store header) in
          List.iter (fun row ->
            List.iter2 (fun expected cell ->
              let actual=Option.get (Lui_layout.rect layout cell) in
              check "Native reference columns must align across every row after resize"
                (abs_float (expected.Lui_scene.x-.actual.x)<0.1 &&
                 abs_float (expected.w-.actual.w)<0.1))
              columns (Lui_store.child_ids store row)) rows)
          (List.filter (fun id -> Lui_store.kind store id="table") ids)) [512.;320.;400.;900.];
      let search_rect=Option.get (Lui_layout.rect layout search) in
      Printf.printf "native shortcut help scale=%.0f search y=%.1f width=%.1f\n%!" scale search_rect.y search_rect.w;
      check "Embedded keymap search must follow the complete syntax reference" (search_rect.y>600.*.scale);
      check "Embedded keymap search must retain a usable width" (search_rect.w>100.*.scale)) [1.;2.];
    send (TextChanged (search,"Undo"));
    check "Filtering embedded keymap must retain the search control" (Lui_store.mem store search);
    let st=Option.get (Sidebar_state.current ()) in
    Runtime.signal_set st.items (List.map (fun (it : Sidebar_state.item) -> {it with collapsed=true}) (Runtime.signal_get st.items));
    ignore (Lui_app.flush app);
    Lui_layout.sync ~scale:1. ~width:512. ~height:720. layout store;
    let panel=Option.get (Lui_store.find_identifier store "sbi-shortcut-settings") in
    check "A collapsed native sidebar panel must occupy only its header"
      (abs_float ((Option.get (Lui_layout.rect layout panel)).h-.32.)<0.1);
    ignore (Lui_app.send app Action.Toggle_right_sidebar);ignore (Lui_app.send app Action.Help_toggle);
    ignore (Lui_app.flush app);send (Press (shortcut_entry ()));
    check "Native repeated shortcut entry must reopen and expand one item"
      ((Lui_app.model app).right_sidebar_open &&
       match Runtime.signal_get st.items with
       | [{Sidebar_state.kind="shortcut-settings";collapsed=false;_}] -> true | _ -> false);
    print_endline "native complete shortcut Help entry, flow and filtering: OK"))


let () = with_test_entry (fun () ->
  let previous_send= !Runtime.app_send and previous_flush= !Runtime.app_flush
  and previous_read= !Runtime.read_model in
  let store=Lui_store.create () and registry=Lui_extension.registry () in
  Logseq_el.register_all registry;Logseq_katex.register registry;Logseq_editor.register registry;Logseq_codemirror.register registry;
  let backend={backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch;true)} in
  let app=Lui_app.create_with_extensions backend registry
    {Model.initial with phase=Model.Ready;route=Model.Bug_report_clipboard}
    (fun model () -> model) (fun _ ms _ -> Page.region ms) in
  Fun.protect ~finally:(fun () ->
    ignore (Lui_app.dispose app);Runtime.app_send:=previous_send;
    Runtime.app_flush:=previous_flush;Runtime.read_model:=previous_read) (fun () ->
    Runtime.app_send:=(fun _ -> false);
    Runtime.app_flush:=(fun () -> ignore (Lui_app.flush app));
    Runtime.read_model:=(fun () -> Lui_app.model app);
    ignore (Lui_app.start app);ignore (Lui_app.flush app);
    check "Native clipboard inspector must mount its scoped paste owner" (Paste_capture.active ());
    let value="Native clipboard café 中文 😀" in
    Editor_keys.on_paste (Ui_dom_native.ev_of (Js.Json.JObject
      ["clipboardData",Ui_dom_native.text_clipboard_data value]));
    ignore (Lui_app.flush app);
    check "Native clipboard result must release paste ownership" (not (Paste_capture.active ()));
    let ids=Lui_store.preorder store in
    let output=List.find_opt (fun id -> Lui_store.string_prop store id "accessibility-identifier"=
      Some "clipboard-inspection-result") ids in
    check "Native clipboard result must contain readable Unicode JSON"
      (match output with
       | None -> false
       | Some id -> let text=Option.get (Lui_store.string_prop store id "text") in
           String.contains text '\n' && I18n.contains text value);
    let layout=Lui_layout.create () in
    List.iter (fun scale ->
      let scene=Lui_scene.create ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:1 ~h:1)
        ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:1 ~h:1) in
      let engine=Text_engine.create ~scene:(fun () -> scene) ~scale:(fun () -> scale) ~store:(fun () -> store) in
      List.iter (fun width ->
        Lui_layout.sync ~scale ~width:(width*.scale) ~height:(720.*.scale)
          ~measure:(fun id text offered _ -> Some (Text_engine.measure_text
            ~width:(Host_interaction.measure_width offered) engine id text)) layout store;
        List.iter (fun key ->
          let action=List.find (fun id -> Lui_store.string_prop store id "accessibility-label"=Some (I18n.t key)) ids in
          let rect=Option.get (Lui_layout.rect layout action) in
          let label_width,_=Text_engine.measure_text engine action (I18n.t key) in
          let required=Float.round (label_width+.24.*.scale) in
          let fits=rect.w+.0.1>=required && rect.h>=28.*.scale in
          if not fits then Printf.eprintf "diagnostic button width=%.0f scale=%.0f label=%s actual=%.2f required=%.2f\n%!"
            width scale (I18n.t key) rect.w required;
          check "Native diagnostic buttons must preserve their complete label and padding during resize" fits)
          ["bug-report.inspector/copy";"bug-report.inspector/create-issue";"bug-report.inspector/back"])
        [900.;480.;320.]) [1.;2.];
    print_endline "native clipboard inspector input, Unicode and layout: OK"))

let () = with_test_entry (fun () ->
  let source={|<p>First paragraph</p><p>Second paragraph</p><ul><li>Blocks</li><li>Pages</li><li>References</li></ul><p>Following paragraph</p><h3>Section heading</h3><ol start="3"><li>First ordered<ul><li>Nested child</li></ul></li><li value="7">Second ordered</li><li>Third ordered</li></ol>|} ^
    String.concat "" (List.init 6 (fun index -> Printf.sprintf "<h%d>Heading %d</h%d>" (index+1) (index+1) (index+1))) in
  let nodes=fst (Render_html.parse_nodes source 0 (String.length source) []) in
  let catalog=Handbook_data.parse {|{:title "Handbook" :children []}|} in
  let store=Lui_store.create () and registry=Lui_extension.registry () in
  let backend={backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch;true)} in
  let app=Lui_app.create_with_extensions backend registry () (fun model () -> model)
    (fun _ _ _ -> Handbook.typography "16px" "24px" 400
      (Lui_elements.column (Handbook.rich_nodes catalog "" ignore nodes))) in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
    ignore (Lui_app.start app);ignore (Lui_app.flush app);
    let ids=Lui_store.preorder store in
    let errors=ref [] in
    let expect label condition=if not condition then errors:=label::!errors in
    List.iter (fun marker -> expect ("Ordered list lost marker " ^ marker)
      (List.exists (fun id -> Lui_store.string_prop store id "text"=Some marker) ids)) ["3.";"7.";"8."];
    expect "Document lists retain their semantic tags"
      (List.length (List.filter (fun id -> Lui_store.string_prop store id "as"=Some "ul") ids)=2 &&
       List.length (List.filter (fun id -> Lui_store.string_prop store id "as"=Some "li") ids)=7);
    let containing kind title=
      let leaf=List.find (fun id -> Lui_store.string_prop store id "text"=Some title) ids in
      let rec parent id=if Lui_store.kind store id=kind then id
        else parent (Option.get (Lui_store.parent store id)) in parent leaf in
    let heading level=containing "heading" ("Heading " ^ string_of_int level) in
    let heading_specs=
      [1,"24px","32px",700,40.;2,"20px","28px",700,36.;3,"18px","28px",600,36.;
       4,"16px","24px",600,32.;5,"14px","20px",600,24.;6,"12px","16px",600,20.] in
    List.iter (fun (level,size,line,weight,_height) ->
      let id=heading level in
      expect (Printf.sprintf "Handbook heading %d retains the reference size, line height and weight" level)
        (Lui_store.string_prop store id "font-size"=Some size &&
         Lui_store.string_prop store id "line-height"=Some line &&
         Lui_store.int_prop store id "font-weight"=Some weight))
      heading_specs;
    let paragraph=containing "paragraph" in
    List.iter (fun scale ->
      let scene=Lui_scene.create ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:1 ~h:1)
        ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:1 ~h:1) in
      let engine=Text_engine.create ~scene:(fun () -> scene) ~scale:(fun () -> scale) ~store:(fun () -> store) in
      List.iter (fun width ->
        let layout=Lui_layout.create () in
        Lui_layout.sync ~scale ~width:(width*.scale) ~height:(1000.*.scale)
          ~measure:(fun id text offered _ -> Some (Text_engine.measure_text
            ~width:(Host_interaction.measure_width offered) engine id text)) layout store;
        let rect title=Option.get (Lui_layout.rect layout (paragraph title)) in
        let first=rect "First paragraph" and second=rect "Second paragraph" in
        let blocks=rect "Blocks" and pages=rect "Pages" and refs=rect "References" in
        let following=rect "Following paragraph" in
        let close actual expected=abs_float (actual/.scale-.expected)<=1. in
        List.iter (fun (level,_,_,_,height) ->
          expect (Printf.sprintf "Handbook heading %d preserves padding at width %.0f scale %.0f" level width scale)
            (close (Option.get (Lui_layout.rect layout (heading level))).h height))
          heading_specs;
        expect "Paragraph margins collapse to one twelve-point gap"
          (close (second.y-.first.y-.first.h) 12.);
        expect "List content keeps the reference indentation"
          (close blocks.x 19.2 && close blocks.w (width-.19.2));
        expect "List items use twenty-four-point lines and four-point gaps"
          (close blocks.h 24. && close (pages.y-.blocks.y) 28. && close (refs.y-.pages.y) 28.);
        expect "List margins collapse with adjacent paragraphs"
          (close (blocks.y-.second.y-.second.h) 12. && close (following.y-.refs.y-.refs.h) 12.);
        expect "Nested list content remains indented beneath its parent item"
          (close ((rect "Nested child").x-.(rect "First ordered").x) 19.2))
        [320.;386.]) [1.;2.];
    List.iter prerr_endline (List.rev !errors);
    check "Native Handbook document flow and ordered lists" (!errors=[]);
    print_endline "native Handbook document flow, nested and ordered lists: OK"))

let () = with_test_entry (fun () ->
  let previous_flush= !Runtime.app_flush and previous_width=Host.inner_width ()
  and previous_height=Host.inner_height () in
  Host.set_window_size 1280. 720.;
  let store=Lui_store.create () and registry=Lui_extension.registry () in
  Logseq_el.register_all registry;Logseq_katex.register registry;
  Logseq_editor.register registry;Logseq_codemirror.register registry;
  let children=List.init 30 (fun index -> Printf.sprintf
    {|{:key "start/topic%d" :title "Topic %d" :content "<p>One <strong>bold</strong></p><p><video controls><source src='./assets/clip.mp4'><track src='./assets/captions.vtt'></video></p><p>After video &#91;&#91;café 中文 😀&#93;&#93;</p><p>Last paragraph</p>"}|} index index)
    |> String.concat " " in
  let catalog=Handbook_data.parse
    ({|{:title "Handbook" :children [{:key "start" :title "Getting started" :children [|} ^ children ^ "]}]}") in
  let loader={Handbook.catalog=(fun () -> Js.Promise.resolve catalog);
    online=(fun () -> Js.Promise.resolve None)} in
  let backend={backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch;true)} in
  let app=Lui_app.create_with_extensions backend registry Model.initial (fun model () -> model)
    (fun _ _ _ -> Lui_elements.stack [Handbook.host ~loader ~controls:(fun open_ _ ->
      Lui_elements.button ~text:"" ~accessibility_identifier:"handbook-test-open" ~on_press:(fun _ -> open_ ()) []) ()]) in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app);
    Runtime.app_flush:=previous_flush;Host.set_window_size previous_width previous_height) (fun () ->
    Runtime.app_flush:=(fun () -> ignore (Lui_app.flush app));
    ignore (Lui_app.start app);ignore (Lui_app.flush app);
    let find id=Option.get (Lui_store.find_identifier store id) in
    let press id=ignore (Lui_app.dispatch_event app (Press (find id)));ignore (Lui_app.flush app) in
    press "handbook-test-open";Host.drain ();ignore (Lui_app.flush app);
    check "Native Handbook loads through its mounted control" (Lui_store.mem store (find "handbook-panel"));
    let retained_panel=find "handbook-panel" in
    List.iter (fun width ->
      let valid=try
        Host.set_window_size width 720.;
        Platform.emit_event "resize" (Js.Json.JObject []);ignore (Lui_app.flush app);
        Lui_store.int_prop store retained_panel "max-width"=Some (max 0 (int_of_float (width-.64.)))
        && Lui_store.int_prop store retained_panel "width"=Some (min 420 (max 0 (int_of_float (width-.64.))))
        && find "handbook-panel"=retained_panel
      with Invalid_argument _ -> false in
      check (Printf.sprintf "Native Handbook survives viewport width %.0f without invalid constraints" width) valid)
      [0.;32.;63.;64.;80.;1280.];
    let layout=Lui_layout.create () in
    List.iter (fun scale ->
      let scene=Lui_scene.create ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:1 ~h:1)
        ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:1 ~h:1) in
      let engine=Text_engine.create ~scene:(fun () -> scene) ~scale:(fun () -> scale) ~store:(fun () -> store) in
      List.iter (fun width ->
        Host.set_window_size width 720.;
        Platform.emit_event "resize" (Js.Json.JObject []);ignore (Lui_app.flush app);
        Lui_layout.sync ~scale ~width:(width*.scale) ~height:(720.*.scale)
          ~measure:(fun id text offered _ -> Some (Text_engine.measure_text
            ~width:(Host_interaction.measure_width offered) engine id text)) layout store;
        let rect=Option.get (Lui_layout.rect layout (find "handbook-panel")) in
        let expected_width=min 420. (width-.64.) in
        Printf.printf "native Handbook width=%.0f scale=%.0f rect=%.2f,%.2f %.2fx%.2f\n%!"
          width scale (rect.x/.scale) (rect.y/.scale) (rect.w/.scale) (rect.h/.scale);
        check "Native Handbook keeps the reference width while resizing" (abs_float (rect.w/.scale-.expected_width)<0.2);
        check "Native Handbook retains its right and bottom inset"
          (abs_float (width-.(rect.x+.rect.w)/.scale-.32.)<0.2 &&
           abs_float (720.-.(rect.y+.rect.h)/.scale-.58.)<0.2);
        check "Native Handbook obeys its viewport height cap"
          (abs_float (rect.h-.Float.round (619.2*.scale))<0.1);
        let body=Option.get (Lui_layout.rect layout (find "handbook-scroll")) in
        let header=Option.get (Lui_layout.rect layout (find "handbook-header")) in
        check "Native Handbook header shares the positioned panel origin"
          (header.x>=rect.x && header.x+.header.w<=rect.x+.rect.w &&
           header.y>=rect.y && header.y+.header.h<=rect.y+.rect.h);
        check "Native Handbook content remains inside its actual painted panel"
          (body.x>=rect.x && body.x+.body.w<=rect.x+.rect.w &&
           body.y>=header.y+.header.h-.0.6 && body.y+.body.h<=rect.y+.rect.h);
        Printf.printf "native Handbook scroll rect=%.2f,%.2f %.2fx%.2f\n%!"
          (body.x/.scale) (body.y/.scale) (body.w/.scale) (body.h/.scale);
        check "Native Handbook has a bounded body below its fixed header"
          (body.h>0. && body.h/.scale<=rect.h/.scale-.48.+.0.2);
        List.iter (fun name ->
          let category=find name in
          let descendants=Lui_store.preorder ~root:category store in
          let icon=List.find (fun id -> Lui_store.kind store id="icon") descendants in
          let fields=List.filter (fun id -> Lui_store.kind store id="text") descendants in
          let title=List.hd fields and subtitle=List.nth fields 1 in
          let rect id=Option.get (Lui_layout.rect layout id) in
          let card=rect category and symbol=rect icon and title=rect title and subtitle=rect subtitle in
          let near a b=abs_float (a/.scale-.b)<=0.6 in
          check "Native Handbook categories keep bottom-aligned icons and start-aligned labels"
            (near (symbol.x-.card.x) 12. && near (symbol.y-.card.y) (card.h/.scale-.34.) &&
             near (title.x-.card.x) 40. && near (subtitle.x-.card.x) 40. &&
             near (subtitle.y-.card.y) (card.h/.scale-.32.) && near subtitle.h 20. &&
             near (title.y+.title.h-.subtitle.y) 0.))
          ["handbook-category-start";"handbook-shortcuts"]) [1280.;600.;400.]) [1.;2.];
    press "handbook-category-start";
    check "Native Handbook category mounts its final topic"
      (Option.is_some (Lui_store.find_identifier store "handbook-topic-start/topic29"));
    press "handbook-topic-start/topic0";
    List.iter (fun scale ->
      let scene=Lui_scene.create ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:1 ~h:1)
        ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:1 ~h:1) in
      let engine=Text_engine.create ~scene:(fun () -> scene) ~scale:(fun () -> scale) ~store:(fun () -> store) in
      List.iter (fun width ->
        Host.set_window_size width 720.;
        Platform.emit_event "resize" (Js.Json.JObject []);ignore (Lui_app.flush app);
        Lui_layout.sync ~scale ~width:(width*.scale) ~height:(720.*.scale)
          ~measure:(fun id text offered _ -> Some (Text_engine.measure_text
            ~width:(Host_interaction.measure_width offered) engine id text)) layout store;
        let rect name=Option.get (Lui_layout.rect layout (find name)) in
        let panel=rect "handbook-panel" and back=rect "handbook-back"
        and copy=rect "handbook-copy-link" and close=rect "handbook-close" in
        let title_id=List.find (fun id -> Lui_store.kind store id="text")
          (Lui_store.child_ids store (find "handbook-back")) in
        let title=Option.get (Lui_layout.rect layout title_id) in
        check "Native Handbook title explicitly aligns its text to the start"
          (Lui_store.string_prop store title_id "text-alignment"=Some "start");
        let near a b=abs_float (a/.scale-.b)<=0.5 in
        check "Native Handbook back control keeps the reference width and left alignment"
          (near (back.x-.panel.x) 13. && near back.w (min 292. (panel.w/.scale-.116.)) &&
           near (title.x-.back.x) 26. && near title.w (back.w/.scale-.26.));
        check "Native Handbook header actions keep eighteen-point icons and twelve-point gaps"
          (near copy.w 18. && near copy.h 18. && near close.w 18. && near close.h 18. &&
           near (close.x-.copy.x-.copy.w) 12. && near (copy.y-.panel.y) 18.))
        [1280.;400.]) [1.;2.];
    check "Native Handbook preserves nested rich content"
      (List.exists (fun id -> Lui_store.string_prop store id "text"=Some "bold") (Lui_store.preorder store));
    let paragraphs=List.filter (fun id -> Lui_store.kind store id="paragraph") (Lui_store.preorder store) in
    let rec paragraph_ancestor id = match Lui_store.parent store id with
      | None -> false
      | Some parent -> Lui_store.kind store parent="paragraph" || paragraph_ancestor parent in
    check "Native Handbook media preserves sibling paragraph structure"
      (List.length paragraphs=4 && not (List.exists paragraph_ancestor paragraphs));
    check "Native Handbook media retains decoded following text"
      (List.exists (fun id -> Lui_store.string_prop store id "text"=
        Some {js|After video [[café 中文 😀]]|js}) (Lui_store.preorder store));
    let previous_scroll=find "handbook-scroll" in
    let next=List.find (fun id -> Lui_store.string_prop store id "accessibility-label"=
      Some (I18n.t "help.handbook/next-chapter")) (Lui_store.preorder store) in
    ignore (Lui_app.dispatch_event app (Press next));ignore (Lui_app.flush app);
    check "Native Handbook chapter navigation replaces the scroll owner"
      (find "handbook-scroll"<>previous_scroll);
    let dismissed_panel=find "handbook-panel" in
    ignore (Lui_app.dispatch_event app (Dismiss dismissed_panel));ignore (Lui_app.flush app);
    check "Dismissing Handbook must dispose the application-owned panel"
      (Lui_store.find_identifier store "handbook-panel"=None);
    press "handbook-test-open";Host.drain ();ignore (Lui_app.flush app);
    check "Handbook reopens as a new mounted session after dismissal"
      (find "handbook-panel"<>dismissed_panel &&
       Option.is_some (Lui_store.find_identifier store "handbook-scroll"));
    press "handbook-close";
    check "Native Handbook closes its mounted surface" (Lui_store.find_identifier store "handbook-panel"=None);
    print_endline "native Handbook mount, responsive geometry and rich content: OK"))

let () = with_test_entry (fun () ->
  let failures = ref [] in
  List.iter (fun scale ->
    List.iter (fun width ->
      List.iter (fun all_pages ->
        List.iter (fun title ->
          let host_cell = ref None in
          let host () = Option.get !host_cell in
          let engine = lazy (Text_engine.create
            ~scene:(fun () -> Lui_host.scene (host ()))
            ~scale:(fun () -> scale) ~store:(fun () -> Lui_host.store (host ()))) in
          let hooks = {Lui_paint.default_hooks with
            text_flow=(fun id width ->
              Text_engine.text_flow (Lazy.force engine) id width);
            text_flow_ops=(fun context id rect color ->
              Text_engine.text_flow_ops (Lazy.force engine) context id rect color);
            text_ops=(fun id rect color text ->
              Text_engine.text_ops (Lazy.force engine) id rect color text)} in
          let h = Lui_host.create ~hooks ~layout:(module Lui_layout)
            ~measure:(fun id _ _ _ ->
              Some (Text_engine.measure (Lui_host.store (host ())) id ~scale))
            ~renderer:{Lui_host.name="table-title-line-test";render=(fun _ -> Bytes.empty)}
            ~width:(int_of_float (width*.scale)) ~height:(int_of_float (200.*.scale)) ~scale () in
          host_cell:=Some h;
          let registry = Lui_extension.registry () in
          Logseq_el.register_all registry;Logseq_katex.register registry;Logseq_codemirror.register registry;
          let app = Lui_app.create_with_extensions
            (Lui_host.backend h (profile MacOS GenericHost)) registry ()
            (fun () () -> ()) (fun context _ _ ->
              let inst = Views_state.make ~sched:context.Lui_ui.ui_scheduler
                ~kind:(if all_pages then Views_state.KAllPages else Views_state.KTagPage "Task")
                ~feature:"title-line-fixture" ~owner:Wire.Nil in
              let blk = Wire.Map
                ([Wire.Keyword "block/uuid",Wire.Uuid "title-line-fixture";
                  Wire.Keyword "block/title",Wire.String title]
                 @ if all_pages then [Wire.Keyword "block/name",Wire.String title] else []) in
              Ui_components.with_props
                [Ui_components.Prop.font_size "14px";Ui_components.Prop.line_height "20px"]
              (Lui_elements.column ~width:(int_of_float width) ~height:200
                [Views_table.title_cell inst ~row_uuid:"title-line-fixture" ~blk
                  (Views_table.title_column ())])) in
          Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
            ignore (Lui_app.start app);ignore (Lui_app.flush app);ignore (Lui_host.repaint h);
            let glyphs = (Lui_host.scene h).Lui_scene.glyphs in
            let top = List.fold_left (fun v g -> min v g.Lui_scene.gbox.gy) infinity glyphs
            and bottom = List.fold_left (fun v g -> max v (g.Lui_scene.gbox.gy+.g.gbox.gh)) neg_infinity glyphs in
            if glyphs=[] || bottom-.top > 24.*.scale then
              failures:=Printf.sprintf
                "Table title wraps inside its fixed row: all_pages=%b width=%.0f scale=%.0f ink_height=%.1f title=%s"
                all_pages width scale ((bottom-.top)/.scale) title :: !failures;
            (* Truncation intentionally gives inline fragments less layout
               width than their natural ink width; the fixed-row glyph
               bounds above are the durable single-line contract. *)
            ()))
          [String.concat " " (List.init 12 (fun _ -> "long title"));
           "A **bold title** followed by enough plain words to overflow its table column";
           "A Unicode title 汉字 café 👋 with enough words to overflow its table column"])
        [false;true]) [180.;320.]) [1.;2.];
  List.iter prerr_endline (List.rev !failures);
  check "Native table titles stay on one line" (!failures=[]);
  print_endline "native single-line table titles: OK")

let () =
  List.iter (fun scale ->
    let store = Lui_store.create () in
    List.iter (Lui_store.apply_op store)
      [CreateNode (990001,Text);CreateNode (990002,Text);
       SetProp (990001,FontSize,StringValue "14px");
       SetProp (990001,LineHeight,StringValue "20px");
       InsertChild (990001,990002,0)];
    let scene = Lui_scene.create
      ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:64 ~h:64)
      ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:64 ~h:64) in
    let engine = Text_engine.create ~scene:(fun () -> scene)
      ~scale:(fun () -> scale) ~store:(fun () -> store) in
    let text = "A long caption that needs several lines in this narrow rectangle" in
    List.iter (fun (parent,child,nowrap) ->
      List.iter (fun (id,value) ->
        Lui_store.apply_op store (match value with
          | None -> RemoveProp (id,WhiteSpace)
          | Some value -> SetProp (id,WhiteSpace,StringValue value)))
        [990001,parent;990002,child];
      let _,measured = Text_engine.measure_text ~width:(80.*.scale) engine 990002 text in
      let painted,_,_ = Text_engine.text_layout engine 990002
        (Lui_scene.rect 0. 0. (80.*.scale) (20.*.scale)) text in
      check "Native caption measure must inherit and override white-space"
        ((measured <= 20.*.scale+.0.01)=nowrap);
      check "Native caption paint must inherit and override white-space"
        ((painted.Host_platform.Text.lay_height <= 20.01)=nowrap))
      [None,None,false;Some "nowrap",None,true;
       Some "nowrap",Some "normal",false;Some "normal",Some "nowrap",true;
       Some "nowrap",None,true;None,None,false]) [1.;2.];
  print_endline "native inherited white-space measure and paint: OK"

let () =
  List.iter (fun scale ->
    let open Lui_protocol in
    let store = Lui_store.create () in
    let title = "Lab Notes" in
    List.iter (Lui_store.apply_op store)
      [CreateNode (1, Text); SetProp (1, TextValue, StringValue title);
       SetProp (1, FontSize, StringValue "14px");
       SetProp (1, WhiteSpace, StringValue "nowrap");
       SetProp (1, TextOverflow, StringValue "ellipsis")];
    let scene = Lui_scene.create
      ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:64 ~h:64)
      ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:64 ~h:64) in
    let engine = Text_engine.create ~scene:(fun () -> scene)
      ~scale:(fun () -> scale) ~store:(fun () -> store) in
    let ink = Lui_scene.color 0 0 0 255 in
    let rect width = Lui_scene.rect 0. 0. width (20. *. scale) in
    let natural, _ = Text_engine.measure_text engine 1 title in
    let plain width =
      scene.Lui_scene.glyphs <- [];
      ignore (Text_engine.text_ops engine 1 (rect width) ink title);
      scene.Lui_scene.glyphs in
    let full = plain (natural +. 1.) in
    let strip_gid glyphs = List.map (fun glyph -> { glyph with Lui_scene.gid = 0 }) glyphs in
    check "Native fitting labels keep their glyphs after pixel snapping"
      (full <> [] && strip_gid (plain (natural -. 0.75)) = strip_gid full);
    check "Native overflowing labels still truncate"
      (strip_gid (plain (natural *. 0.6)) <> strip_gid full);
    Lui_store.apply_op store (SetProp (1, LineClamp, IntValue 1));
    let clamped width =
      let _, layout, _ = Option.get (Text_engine.shaped_flow_in_rect engine 1 (rect width)) in
      layout.Host_platform.Text.lay_text in
    check "Native fitting clamped labels keep their title after pixel snapping"
      (clamped (natural -. 0.75) = title);
    check "Native overflowing clamped labels still truncate"
      (clamped (natural *. 0.6) <> title)) [1.; 2.];
  print_endline "native fitting short titles: OK"

let () = with_test_entry (fun () ->
  let module W = Lui_window in
  let previous_read = !Runtime.read_model and previous_send = !Runtime.app_send
  and previous_flush = !Runtime.app_flush
  and previous_width = Host.inner_width () and previous_height = Host.inner_height () in
  let failures = ref [] in
  let expect message condition = if not condition then failures:=message::!failures in
  Fun.protect ~finally:(fun () ->
    Runtime.read_model:=previous_read;Runtime.app_send:=previous_send;
    Runtime.app_flush:=previous_flush;Host.set_window_size previous_width previous_height) (fun () ->
    Host.set_window_size 1440. 900.;
    List.iter (fun scale ->
      let host = Lui_host.create ~hooks:Lui_paint.default_hooks ~layout:(module Lui_layout)
        ~measure:(fun _ text _ _ -> Some (float_of_int (String.length text)*.7.*.scale,20.*.scale))
        ~renderer:{Lui_host.name="page-menu-input-test";render=(fun _ -> Bytes.empty)}
        ~width:(int_of_float (1440.*.scale)) ~height:(int_of_float (900.*.scale)) ~scale () in
      let registry = Lui_extension.registry () in
      Logseq_el.register_all registry;Logseq_katex.register registry;Logseq_codemirror.register registry;
      let app = Lui_app.create_with_extensions (Lui_host.backend host (profile MacOS GenericHost))
        registry Model.initial Update.update (fun _ ms _ ->
          Lui_elements.stack ~width:1440 ~height:900
            [Ui_components.with_props [Ui_components.Prop.padding_right 48]
               (Ui_parts.int_prop Lui_protocol.WidthValue
                  ~value:(reactive (fun model -> if model.Model.right_sidebar_open then 900 else 1440) ms)
                  (Lui_elements.row ~height:48 ~main:`end_ ~cross:`center [Chrome.dots_btn]));
             reactive ~equal:(fun a b -> a.Model.page_menu=b.Model.page_menu)
               (fun model -> Page_menu.dialog_view model) ms]) in
      let closes = ref 0 in
      Runtime.read_model:=(fun () -> Lui_app.model app);
      Runtime.app_flush:=(fun () -> ignore (Lui_app.flush app));
      Runtime.app_send:=(fun action ->
        (match action with Action.Page_menu_set None -> incr closes | _ -> ());
        Lui_app.send app action);
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        ignore (Lui_app.start app);ignore (Lui_app.flush app);
        let store = Lui_host.store host and ui = W.Ui.create () and rects = W.Rects.create () in
        W.Ui.set_scale ui scale;
        W.Ui.set_content_rect ui (fun id -> W.Rects.get rects id);
        let refresh () =
          ignore (Lui_host.repaint host);Hashtbl.clear rects;
          List.iter (fun id -> Option.iter (Hashtbl.replace rects id)
            (Lui_host.layout_rect host id)) (Lui_store.preorder store);
          W.Ui.notify_layout ui in
        let deliver actions =
          List.iter (function W.Dispatch event -> ignore (Lui_app.dispatch_event app event)
            | _ -> ()) actions;
          ignore (Lui_app.flush app);refresh () in
        let input event = deliver (W.Ui.handle ui store rects event) in
        let trigger = Option.get (Lui_store.find_identifier store "toolbar-dots-btn") in
        let open_ () = (Lui_app.model app).Model.page_menu<>None in
        let popup () = List.find_opt (fun id -> Lui_store.kind store id="popover")
          (Lui_store.preorder store) in
        let click_trigger () =
          let r=W.Rects.get rects trigger in
          let x=(r.x+.r.w/.2.)/.scale and y=(r.y+.r.h/.2.)/.scale in
          input (W.Input.Move (x,y));
          input (W.Input.Button_down (x,y,W.Input.Left,1,W.Input.mods_none));
          input (W.Input.Button_up (x,y,W.Input.Left,W.Input.mods_none)) in
        let escape () = input (W.Input.Key_down (W.Input.Escape,W.Input.mods_none,false)) in
        let normalize () =
          Runtime.send (Action.Page_menu_set None);refresh ();
          input (W.Input.Move (10.,850.));closes:=0 in
        refresh ();
        click_trigger ();
        expect "Native More pointer must open its application-owned menu" (open_ () && Option.is_some (popup ()));
        let menu=popup () in
        Option.iter (fun id ->
          let r=W.Rects.get rects id in
          let trigger_rect=W.Rects.get rects trigger in
          Printf.printf "native More scale=%.0f viewport=%.0f/%.0f menu=%.1f,%.1f %.1fx%.1f trigger=%.1f,%.1f %.1fx%.1f\n%!"
            scale (Ui_services.dom_viewport_width ()) (Ui_services.dom_viewport_height ())
            (r.x/.scale) (r.y/.scale) (r.w/.scale) (r.h/.scale)
            (trigger_rect.x/.scale) (trigger_rect.y/.scale) (trigger_rect.w/.scale) (trigger_rect.h/.scale);
          expect "Native More menu must retain its reference trailing edge and header gap"
            (abs_float ((r.x+.r.w)/.scale -. min 1432. ((trigger_rect.x+.trigger_rect.w)/.scale+.33.))<0.6
             && abs_float (r.y-.trigger_rect.y-.trigger_rect.h)<0.6*.scale);
          let rows=List.filter (fun child -> Lui_store.kind store child="menu-item")
            (Lui_store.child_ids store id) in
          List.iter (fun row ->
            expect "Native menu rows must retain the reference thirty-two-point height"
              (abs_float ((W.Rects.get rects row).h/.scale-.32.)<0.6)) rows;
          let rec gaps = function
            | a::(b::_ as rest) ->
                let first=W.Rects.get rects a and second=W.Rects.get rects b in
                expect "Native menus must not add a popover gap between consecutive rows"
                  (abs_float (second.y-.first.y-.first.h)<0.6*.scale);
                gaps rest
            | _ -> () in
          gaps rows) menu;
        Runtime.send Action.Toggle_right_sidebar;refresh ();
        expect "Header width changes must preserve the mounted More menu" (popup ()=menu);
        Option.iter (fun id ->
          let r=W.Rects.get rects id and trigger_rect=W.Rects.get rects trigger in
          expect "Native More menu must follow its trigger when the sidebar changes header width"
            (abs_float (r.x+.r.w-.trigger_rect.x-.trigger_rect.w-.33.*.scale)<0.6*.scale)) (popup ());
        Runtime.send Action.Toggle_right_sidebar;refresh ();
        escape ();
        expect "Native Escape must close the owning menu exactly once" (not (open_ ()) && !closes=1);
        expect "Native Escape must dispose the menu rather than retain an inert surface"
          (Option.is_some menu && popup ()=None);
        input (W.Input.Move (10.,850.));
        expect "Native Escape must return keyboard focus to More" (W.Ui.focused ui=trigger);
        input (W.Input.Key_down (W.Input.Return,W.Input.mods_none,false));
        expect "Enter on restored More focus must reopen its menu" (open_ ());
        normalize ();click_trigger ();closes:=0;
        click_trigger ();
        expect "Pressing More again must close once without reopening" (not (open_ ()) && !closes=1);
        normalize ();click_trigger ();closes:=0;
        input (W.Input.Button_down (400.,500.,W.Input.Left,1,W.Input.mods_none));
        input (W.Input.Button_up (400.,500.,W.Input.Left,W.Input.mods_none));
        expect "Native outside press must close the page menu exactly once" (not (open_ ()) && !closes=1);
        normalize ();
        Runtime.send (Action.Page_menu_set (Some (300.,100.,100.,false,None)));refresh ();
        Option.iter (fun id ->
          let r=W.Rects.get rects id in
          expect "Native context menu must center on its point anchor"
            (abs_float (r.x/.scale-.160.)<0.6 && abs_float (r.y/.scale-.100.)<0.6)) (popup ());
        escape ();
        expect "Native context menus must share Escape dismissal" (not (open_ ()) && !closes=1);
        normalize ();
        Runtime.send (Action.Page_menu_set (Some (300.,850.,870.,false,None)));refresh ();
        Option.iter (fun id ->
          let r=W.Rects.get rects id in
          expect "Native context menu must flip above a low anchor without leaving the viewport"
            (abs_float ((r.y+.r.h)/.scale-.850.)<0.6 && r.y>=0.)) (popup ());
        escape ();
        Host.set_window_size 1440. 200.;
        Lui_host.resize host ~width:(int_of_float (1440.*.scale))
          ~height:(int_of_float (200.*.scale)) ~scale;
        refresh ();click_trigger ();
        let retained=popup () in
        List.iter (fun height ->
          Host.set_window_size 1440. height;
          Lui_host.resize host ~width:(int_of_float (1440.*.scale))
            ~height:(int_of_float (height*.scale)) ~scale;
          refresh ();
          expect "Window resizing must retain the open page menu" (popup ()=retained);
          Option.iter (fun id ->
            let r=W.Rects.get rects id in
            let expected=Float.min 234. (height-.45.) in
            expect (Printf.sprintf "More must use live five-point viewport clearance: height=%.0f scale=%.0f actual=%.1f expected=%.1f"
              height scale (r.h/.scale) expected)
              (abs_float (r.y/.scale-.40.)<0.6 && abs_float (r.h/.scale-.expected)<0.6)) (popup ()))
          [200.;900.;260.;900.];
        escape ())) [1.;2.]);
  List.iter prerr_endline (List.rev !failures);
  check "Native page menu pointer, keyboard and focus lifecycle" (!failures=[]);
  print_endline "native page menu pointer, keyboard and focus lifecycle: OK")

let () =
  let failures = ref [] in
  List.iter (fun (email,expected) ->
    if Page_menu.mask_email email<>expected then failures:=email::!failures)
    ["","";"a","a";"@..","@..";
     "test@example.com","t***@*******.**m";
     {js|é@ab.c|js},{js|é@**.c|js};
     {js|中文@例子.测试|js},{js|中*@**.*试|js};
     {js|😀中@é.文|js},{js|😀*@*.文|js};
     {js|éx@aa.ź|js},{js|é*@**.ź|js};
     {js|👩‍💻x@a.z|js},{js|👩‍💻*@*.z|js};
     {js|🇨🇳x@a.z|js},{js|🇨🇳*@*.z|js}];
  List.iter (fun email -> prerr_endline ("Unicode email masking failed: "^email)) (List.rev !failures);
  check "Native email masking preserves complete Unicode graphemes" (!failures=[]);
  print_endline "native Unicode email masking: OK"


let () = with_test_entry (fun () ->
  let module W = Lui_window in
  let previous_flush = !Runtime.app_flush and previous_hash = !Platform.hash_ref
  and previous_back = !Platform.back_stack and previous_forward = !Platform.fwd_stack
  and previous_hash_listeners = !Platform.hash_change_fns in
  let event_name = "ls:open-right-sidebar" in
  let previous_listeners = Hashtbl.find_opt Platform.window_listeners event_name in
  let failures = ref [] in
  let expect message condition = if not condition then failures:=message::!failures in
  Fun.protect ~finally:(fun () ->
    Runtime.app_flush:=previous_flush;Platform.hash_ref:=previous_hash;
    Platform.back_stack:=previous_back;Platform.fwd_stack:=previous_forward;
    Platform.hash_change_fns:=previous_hash_listeners;
    match previous_listeners with
    | Some listeners -> Hashtbl.replace Platform.window_listeners event_name listeners
    | None -> Hashtbl.remove Platform.window_listeners event_name) (fun () ->
    Platform.hash_change_fns:=[];
    List.iter (fun scale -> List.iter (fun width ->
      let opened = ref [] in
      Hashtbl.replace Platform.window_listeners event_name [fun payload ->
        opened:=payload::!opened];
      let host = Lui_host.create ~hooks:Lui_paint.default_hooks ~layout:(module Lui_layout)
        ~measure:(fun _ text _ _ -> Some (float_of_int (String.length text)*.7.*.scale,20.*.scale))
        ~renderer:{Lui_host.name="table-title-actions-test";render=(fun _ -> Bytes.empty)}
        ~width:(int_of_float (width*.scale)) ~height:(int_of_float (100.*.scale)) ~scale () in
      let registry = Lui_extension.registry () in
      Logseq_el.register_all registry;Logseq_katex.register registry;Logseq_codemirror.register registry;
      let app = Lui_app.create_with_extensions (Lui_host.backend host (profile MacOS GenericHost))
        registry () (fun () () -> ()) (fun context _ _ ->
          let inst = Views_state.make ~sched:context.Lui_ui.ui_scheduler
            ~kind:(Views_state.KTagPage "Task") ~feature:"title-actions" ~owner:Wire.Nil in
          let cell uuid title = Views_table.title_cell inst ~row_uuid:uuid
            ~blk:(Wire.Map [Wire.kw "block/title",Wire.String title]) (Views_table.title_column ()) in
          Lui_elements.column ~gap:0 ~width:(int_of_float width) ~height:100
            [cell "title-actions-first" "A very long title that must fill the cell without reserving button space";
             cell "title-actions-second" "Another title"]) in
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        ignore (Lui_app.start app);ignore (Lui_app.flush app);
        Runtime.app_flush:=(fun () -> ignore (Lui_app.flush app));
        let store = Lui_host.store host and ui = W.Ui.create () and rects = W.Rects.create () in
        W.Ui.set_scale ui scale;W.Ui.set_content_rect ui (fun id -> W.Rects.get rects id);
        let refresh () =
          ignore (Lui_host.repaint host);Hashtbl.clear rects;
          List.iter (fun id -> Option.iter (Hashtbl.replace rects id) (Lui_host.layout_rect host id))
            (Lui_store.preorder store);W.Ui.notify_layout ui in
        let input event =
          List.iter (function W.Dispatch event -> ignore (Lui_app.dispatch_event app event) | _ -> ())
            (W.Ui.handle ui store rects event);
          ignore (Lui_app.flush app);refresh () in
        let has_class id cls = match Lui_store.string_prop store id "style-class" with
          | Some value -> List.mem cls (String.split_on_char ' ' value) | None -> false in
        let titles = List.filter (fun id -> has_class id "table-block-title") (Lui_store.preorder store) in
        let ghosts = List.map (fun title -> List.find (fun id -> has_class id "ls-title-ghosts")
          (Lui_store.child_ids store title)) titles in
        let first = List.hd titles and first_ghost = List.hd ghosts in
        let opacity id = Option.value (Lui_store.float_prop store id "opacity") ~default:1. in
        refresh ();
        expect "Table title actions must be hidden before hover on every row"
          (List.for_all (fun id -> opacity id=0.) ghosts);
        List.iter2 (fun title ghost ->
          let r=W.Rects.get rects title and g=W.Rects.get rects ghost in
          expect "The title hover owner must fill its thirty-two-point row"
            (abs_float (r.h/.scale-.32.)<0.6);
          expect "Native paint must clip title ink and trailing action padding to the title bounds"
            (List.exists (function Lui_scene.Push_clip clip ->
              let c=clip.Lui_scene.crect in
              abs_float (c.x-.r.x)<0.6*.scale && abs_float (c.y-.r.y)<0.6*.scale &&
              abs_float (c.w-.r.w)<0.6*.scale && abs_float (c.h-.r.h)<0.6*.scale
              | _ -> false) (Lui_host.scene host).Lui_scene.ops);
          expect "Table title actions must overlay the trailing edge without consuming title width"
            (abs_float ((g.x+.g.w-.r.x-.r.w)/.scale-.4.)<0.6 &&
             abs_float ((g.y-.r.y)/.scale-.4.)<0.6 && abs_float (g.w/.scale-.48.)<0.6);
          List.iter (fun button -> let b=W.Rects.get rects button in
            expect "Table title action targets must match the reference twenty-four-point size"
              (abs_float (b.w/.scale-.24.)<0.6 && abs_float (b.h/.scale-.24.)<0.6))
            (Lui_store.child_ids store ghost)) titles ghosts;
        let r=W.Rects.get rects first in
        let press_at x y =
          Lui_query.press_target store (Lui_query.hit_path store rects ~x ~y) in
        let caption_target dy = press_at (r.x+.20.*.scale) (r.y+.dy*.scale) in
        let center = caption_target 16. in
        expect "The full title band must be editable, including above and below the text"
          (Option.is_some center && caption_target 1.=center && caption_target 31.=center);
        input (W.Input.Move ((r.x+.20.*.scale)/.scale,(r.y+.16.*.scale)/.scale));
        expect "Hovering a title must reveal only that row's retained actions"
          (opacity first_ghost=1. && opacity (List.nth ghosts 1)=0.);
        input (W.Input.Move ((r.x+.r.w)/.scale+.2.,(r.y+.16.*.scale)/.scale));
        expect "The clipped trailing padding must not extend the title hover target"
          (opacity first_ghost=0.);
        input (W.Input.Move ((r.x+.20.*.scale)/.scale,(r.y+.16.*.scale)/.scale));
        let buttons = Lui_store.child_ids store first_ghost in
        let arrow = List.find (fun id -> Lui_store.string_prop store id "accessibility-label"=
          Some (I18n.t "ui/open")) buttons in
        let sidebar = List.find (fun id -> Lui_store.string_prop store id "accessibility-label"=
          Some (I18n.t "sidebar.right/open")) buttons in
        let click id = let b=W.Rects.get rects id in
          let x=(b.x+.b.w/.2.)/.scale and y=(b.y+.b.h/.2.)/.scale in
          input (W.Input.Move (x,y));
          expect "Title buttons must receive their own presses without activating the editor"
            (press_at (x*.scale) (y*.scale) = Some id && center <> Some id);
          expect "Moving into a title action must not hide its owning row" (opacity first_ghost=1.);
          input (W.Input.Button_down (x,y,W.Input.Left,1,W.Input.mods_none));
          input (W.Input.Button_up (x,y,W.Input.Left,W.Input.mods_none)) in
        Platform.hash_ref:="#/page/Task";opened:=[];
        click arrow;
        expect "Open must navigate to the row without opening a sidebar"
          (Platform.location_hash ()="#/page/title-actions-first" && !opened=[]);
        Platform.hash_ref:="#/page/Task";opened:=[];
        click sidebar;
        expect "Open in sidebar must dispatch once without changing the main route"
          (Platform.location_hash ()="#/page/Task" && List.length !opened=1);
        input (W.Input.Move (10.,90.));
        expect "Leaving a title must hide its retained actions without remounting"
          (opacity first_ghost=0. && List.for_all (Lui_store.mem store) buttons))) [160.;400.]) [1.;2.]);
  List.iter prerr_endline (List.rev !failures);
  check "Native table title action visibility, layout and routing" (!failures=[]);
  print_endline "native table title action visibility, layout and routing: OK")

let () = with_test_entry (fun () ->
  let failures=ref [] in
  let expect message condition=if not condition then failures:=message::!failures in
  let previous_worker= !Runtime.worker and previous_read= !Runtime.read_model
  and previous_flush= !Runtime.app_flush and previous_send= !Runtime.app_send
  and previous_editor= !Editor_state.st and previous_fields= !Editor_state.field_sigs_opt
  and previous_sources= !Editor_state.extra_sources and previous_sink= !Editor_sink.current
  and previous_stack= !Views_popup.stack_cells and previous_open= !Views_popup.open_cells
  and previous_popups= !Views_popup.open_popups
  and previous_pending= !Editor_state.structure_owner
  and previous_queue=Queue.copy Editor_state.pending_edit_actions
  and previous_real= !Editor_state.pending_edit_real
  and previous_reload= !Runtime.reload_current_view
  and previous_owned_reload= !Runtime.reload_current_view_owned
  and previous_refresh=Runtime.hooks.refresh_after_ops
  and previous_properties=Runtime.hooks.refresh_property_areas in
  Fun.protect ~finally:(fun () ->
    Runtime.worker:=previous_worker;Runtime.read_model:=previous_read;
    Runtime.app_flush:=previous_flush;Runtime.app_send:=previous_send;
    Editor_state.st:=previous_editor;Editor_state.field_sigs_opt:=previous_fields;
    Editor_state.extra_sources:=previous_sources;Editor_sink.current:=previous_sink;
    Views_popup.stack_cells:=previous_stack;Views_popup.open_cells:=previous_open;
    Views_popup.open_popups:=previous_popups;
    Editor_state.structure_owner:=previous_pending;
    Queue.clear Editor_state.pending_edit_actions;
    Queue.iter (fun f -> Queue.add f Editor_state.pending_edit_actions) previous_queue;
    Editor_state.pending_edit_real:=previous_real;
    Runtime.reload_current_view:=previous_reload;
    Runtime.reload_current_view_owned:=previous_owned_reload;
    Runtime.hooks.refresh_after_ops<-previous_refresh;
    Runtime.hooks.refresh_property_areas<-previous_properties;
    Editor_actions.cancel_pending_focus ()) (fun () ->
    List.iter (fun scale -> List.iter (fun (exit,changed,type_during_save) ->
      let rapid=exit="rapid" in
      let expect message condition=expect
        (Printf.sprintf "%s changed=%b typing=%b: %s" exit changed type_during_save message) condition in
      reset_view_state ();
      Editor_state.extra_sources:=[];Views_popup.stack_cells := [];
      Views_popup.open_cells := [];Views_popup.open_popups:=[];
      set_structure_gate_pending false;Queue.clear Editor_state.pending_edit_actions;
      Editor_state.pending_edit_real:=0;
      Runtime.reload_current_view:=(fun () -> Js.Promise.resolve ());
      Runtime.reload_current_view_owned:=(fun origin ->
        Js.Promise.resolve (Runtime.Reload_unchanged origin));
      let writes=ref [] and complete=ref (fun () -> ()) in
      let refreshed ()=Subs_state.task_of_promise (Js.Promise.resolve ()) in
      Runtime.hooks.refresh_after_ops<-refreshed;
      Runtime.hooks.refresh_property_areas<-refreshed;
      Runtime.worker:=Some {Worker_client.invoke_fn=(fun method_ args ->
        match method_ with
        | "thread-api/apply-outliner-ops" ->
            writes:=args::!writes;
            Js.Promise.make (fun ~resolve ~reject:_ ->
              complete:=(fun () -> resolve Wire.Nil [@u]))
        | _ -> failwith ("Unexpected inline title request: " ^ method_));
        on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
      let title="café 中文 😀" in
      let uuid=Printf.sprintf "inline-table-title-%s-%b-%b-%.0f" exit changed type_during_save scale in
      let blk=Wire.Map [Wire.kw "block/uuid",Wire.Uuid uuid;
        Wire.kw "db/id",Wire.Int 101;Wire.kw "block/title",Wire.String title] in
      let host=Lui_host.create ~hooks:Lui_paint.default_hooks ~layout:(module Lui_layout)
        ~measure:(fun _ text _ _ -> Some (float_of_int (String.length text)*.7.*.scale,24.*.scale))
        ~renderer:{Lui_host.name="inline-title-test";render=(fun _ -> Bytes.empty)}
        ~width:(int_of_float (1000.*.scale)) ~height:(int_of_float (600.*.scale)) ~scale () in
      let store=Lui_host.store host in
      let registry=Lui_extension.registry () in
      Logseq_el.register_all registry;Logseq_katex.register registry;Logseq_codemirror.register registry;Logseq_editor.register registry;
      let model={Model.initial with repo=Some "inline-title-fixture";route=Model.Page "Task"} in
      let app=Lui_app.create_with_extensions (Lui_host.backend host (profile MacOS GenericHost))
        registry model (fun model () -> model) (fun context _ _ ->
          Editor_state.ensure context;
          let inst=Views_state.make ~sched:context.Lui_ui.ui_scheduler
            ~kind:(Views_state.KTagPage "Task") ~feature:"inline-title" ~owner:Wire.Nil in
          Lui_elements.column ~width:360 ~margin_left:100 ~margin_top:100
            [Views_table.title_cell inst ~row_uuid:uuid ~blk
            (Views_table.title_column ());Views_popup.layer]) in
      Fun.protect ~finally:(fun () ->
        Views_popup.close_all ();ignore (Lui_app.dispose app)) (fun () ->
        ignore (Lui_app.start app);ignore (Lui_app.flush app);
        Runtime.read_model:=(fun () -> Lui_app.model app);
        Runtime.app_flush:=(fun () -> ignore (Lui_app.flush app));
        Runtime.app_send:=(fun _ -> failwith "Inline title edit must not navigate");
        let ids ()=Lui_store.preorder store in
        let find identifier=List.find_opt (fun id -> Lui_store.string_prop store id
          "accessibility-identifier"=Some identifier) (ids ()) in
        let sink ()=find ("edit-block-" ^ uuid) in
        let caption=List.find (fun id -> Lui_store.string_prop store id "text"=Some title) (ids ()) in
        let rec pressable id=if Lui_store.bool_prop store id "press-enabled" then id
          else pressable (Option.get (Lui_store.parent store id)) in
        ignore (Lui_app.dispatch_event app (Press (pressable caption)));
        for _=1 to 16 do Host.drain ();ignore (Lui_app.flush app) done;
        expect "Normal table title click must open the shared inline rich-text editor"
          (Option.is_some (sink ()));
        expect "Inline title editing must keep its owning page and avoid a sidebar"
          ((Lui_app.model app).Model.route=Model.Page "Task"
           && not (Lui_app.model app).Model.right_sidebar_open);
        match sink () with
        | None -> ()
        | Some sink_id ->
          ignore (Lui_host.repaint host);
          let rect id=Option.get (Lui_host.layout_rect host id) in
          let popup=rect (Option.get (find "ls-table-block-editor")) in
          let content=rect (List.find (fun id -> Lui_store.string_prop store id "style-class"
            =Some "ls-table-block") (ids ())) in
          let anchor=rect (List.find (fun id -> match Lui_store.string_prop store id
            "accessibility-identifier" with Some id -> String.starts_with ~prefix:"table-title-" id
            | None -> false) (ids ())) in
          let editor=rect (Option.get (find ("editor-edit-block-" ^ uuid))) in
          expect "Inline editor content must align with the cell top and retain reference widths"
            (abs_float ((content.y-.anchor.y)/.scale)<0.6 && abs_float (content.w/.scale-.342.)<0.6
             && abs_float (editor.w/.scale-.338.)<0.6 && abs_float (popup.w/.scale-.358.)<0.6
             && abs_float ((popup.x+.popup.w/.2.-.anchor.x-.anchor.w/.2.)/.scale)<0.6);
          if exit = "Enter" && not changed then begin
            let rects = Lui_window.Rects.create () in
            Lui_store.iter_preorder store (fun id ->
              Option.iter (Hashtbl.replace rects id) (Lui_host.layout_rect host id));
            let path = Lui_window.hit_path store rects
              ~x:(popup.x +. 2. *. scale) ~y:(editor.y +. editor.h /. 2.) in
            expect "The rich-text editor must own a drag starting in the table's left padding"
              (List.mem (Option.get (Lui_store.parent store sink_id)) path)
          end;
          expect "Inline editing must preserve Unicode and initially place the caret at the end"
            (match Editor_state.editing () with Some e ->
              e.buffer=title && e.model.caret=String.length title | None -> false);
          let emit name fields=ignore (Lui_app.dispatch_event app
            (ExtensionEvent (Option.get (sink ()),Editor_sink.identifier,name,fields)));
            if not rapid then ignore (Lui_app.flush app) in
          let key ?(shift=false) ?(meta=false) key=emit "key" (String_map.empty
            |> String_map.add "key" (StringValue key)
            |> String_map.add "shift" (BoolValue shift)
            |> String_map.add "meta" (BoolValue meta)) in
          let insert text=emit "insert" (String_map.singleton "text" (StringValue text)) in
          let submitted_title=if rapid then "Rapid café 中文 😀" ^ String.make 200 'x'
            else title ^ "\nMore text" in
          if rapid then begin
            key ~meta:true "a";insert "Rapid ";insert "café 中文 😀";
            for _=1 to 200 do insert "x" done
          end else if changed then begin
            key ~shift:true "Enter";insert "More text";
            expect "Shift+Enter in a table title must insert a rich-text newline"
              (match Editor_state.editing () with Some e -> e.buffer=title ^ "\nMore text" | None -> false)
          end;
          if exit="outside" then begin
            let popup=List.find (fun id -> Lui_window.event_supported store id (Dismiss id)) (ids ()) in
            ignore (Lui_app.dispatch_event app (Dismiss popup))
          end else key (if rapid then "Enter" else exit);
          for _=1 to 16 do Host.drain ();ignore (Lui_app.flush app) done;
          expect "Inline Enter, Escape and outside press must save only changed titles"
            (List.length !writes=(if changed then 1 else 0));
          if changed then begin
            expect "The inline editor must stay mounted while saving"
              (Option.is_some (sink ()) && Option.is_some (Editor_state.editing ()));
            expect "Submitting a table title must save the current block without splitting it"
              (match !writes with [[_;Wire.Array [Wire.Array [Wire.Keyword "save-block";
                Wire.Array [block;_]]];_]] ->
                  Wire.map_get_uuid block "block/uuid"=Some uuid
                  && Wire.map_get_string block "block/title"=Some submitted_title
               | _ -> false);
            if type_during_save then insert " still typing";
            (!complete) ();
            for _=1 to 24 do Host.drain ();ignore (Lui_app.flush app) done;
            if type_during_save then begin
              expect "A completed save must not discard input typed while it was pending"
                (Option.is_some (sink ()) && match Editor_state.editing () with
                  Some e -> e.buffer=title ^ "\nMore text still typing" | None -> false);
              key "Enter";
              for _=1 to 16 do Host.drain ();ignore (Lui_app.flush app) done;
              (!complete) ();
              for _=1 to 24 do Host.drain ();ignore (Lui_app.flush app) done
            end
          end;
          expect "A saved inline title must close both its editor and popup"
            (sink ()=None && Editor_state.editing ()=None && !Views_popup.open_popups=[]);
          expect "Closing inline editing must release its temporary block lookup source"
            (Editor_state.find uuid=None);
          expect "Closing inline editing must restore a live selection scope for subsequent input"
            (let current=Editor_state.value () in
             current.selection_scope="main" &&
             try ignore (Editor_state.blocks_in_scope current.selection_scope);true
             with Not_found -> false)))
      ["Enter",false,false;"Escape",false,false;"outside",false,false;
       "Enter",true,false;"Escape",true,false;"outside",true,false;"Enter",true,true;
       "rapid",true,false]) [1.;2.];
    List.iter prerr_endline (List.rev !failures);
    check "Table titles edit in place and commit through the shared rich-text editor" (!failures=[]);
    print_endline "table inline rich-text editing lifecycle: OK"))

let () = with_test_entry (fun () ->
  List.iter (fun scale ->
    let host_ref = ref None in
    let host () = Option.get !host_ref in
    let engine = lazy (Text_engine.create ~scene:(fun () -> Lui_host.scene (host ()))
      ~scale:(fun () -> scale) ~store:(fun () -> Lui_host.store (host ()))) in
    let hooks = {Lui_paint.default_hooks with
      text_flow=(fun id width -> Text_engine.text_flow (Lazy.force engine) id width);
      text_flow_ops=(fun context id rect color -> Text_engine.text_flow_ops (Lazy.force engine) context id rect color);
      text_ops=(fun id rect color text -> Text_engine.text_ops (Lazy.force engine) id rect color text)} in
    let h = Lui_host.create ~hooks ~layout:(module Lui_layout)
      ~measure:(fun id text offered _ -> Some (Text_engine.measure_text
        ~width:(Host_interaction.measure_width offered) (Lazy.force engine) id text))
      ~renderer:{Lui_host.name="empty-block-height";render=(fun _ -> Bytes.empty)}
      ~width:(int_of_float (400.*.scale)) ~height:(int_of_float (300.*.scale)) ~scale () in
    host_ref := Some h;
    let registry = Lui_extension.registry () in
    Logseq_el.register_all registry; Logseq_katex.register registry;
    Logseq_codemirror.register registry; Logseq_editor.register registry;
    let app = Lui_app.create_with_extensions (Lui_host.backend h (profile MacOS GenericHost))
      registry () (fun () () -> ()) (fun context _ _ ->
        reset_view_state (); Editor_state.ensure context;
        let sample ~editing label source =
          let view = if editing then
              Edit_view.view ~block_id:label ~cls:"" ~on_input:(fun _ -> ())
                ~model:(Signal.constant context.Lui_ui.ui_scheduler (Edit_model.create source))
                ~frame:(Signal.constant context.Lui_ui.ui_scheduler Edit_input.empty_frame)
            else Tree.content_el ~scope:"main" ~editable:true ~live:`Stored
              ~mirror:(Signal.constant context.Lui_ui.ui_scheduler None) label
              (Model.empty_block ~uuid:label ~title:source ~is_page:false) in
          Lui_elements.row ~accessibility_identifier:label [view] in
        Ui_components.with_props [Ui_components.Prop.font_size "16px"; Ui_components.Prop.line_height "24px"]
          (Lui_elements.column [sample ~editing:false "empty-read" "";
            sample ~editing:false "single-read" "x";
            sample ~editing:true "empty-edit" "";
            sample ~editing:true "single-edit" "x"])) in
    Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
      ignore (Lui_app.start app); ignore (Lui_app.flush app); ignore (Lui_host.repaint h);
      let store = Lui_host.store h in
      List.iter (fun label ->
        let node = List.find (fun id -> Lui_store.string_prop store id "accessibility-identifier"=Some label)
          (Lui_store.preorder store) in
        let rect = Option.get (Lui_host.layout_rect h node) in
        check (Printf.sprintf "%s must occupy one line at scale %.0f, got %.1f" label scale rect.Lui_scene.h)
          (abs_float (rect.h-.24.*.scale)<0.1))
        ["empty-read";"single-read";"empty-edit";"single-edit"])) [1.;2.];
  print_endline "native empty block read/edit single-line height: OK")

let () = with_test_entry (fun () ->
  let failures=ref [] in
  let expect label condition=if not condition then failures:=label::!failures in
  List.iter (fun scale -> List.iter (fun width ->
    let host_ref=ref None in
    let host ()=Option.get !host_ref in
    let engine=lazy (Text_engine.create ~scene:(fun () -> Lui_host.scene (host ()))
      ~scale:(fun () -> scale) ~store:(fun () -> Lui_host.store (host ()))) in
    let hooks={Lui_paint.default_hooks with
      text_flow=(fun id width -> Text_engine.text_flow (Lazy.force engine) id width);
      text_flow_ops=(fun ctx id rect color -> Text_engine.text_flow_ops (Lazy.force engine) ctx id rect color);
      text_ops=(fun id rect color text ->
      Text_engine.text_ops (Lazy.force engine) id rect color text)} in
    let h=Lui_host.create ~hooks ~layout:(module Lui_layout)
      ~measure:(fun id text offered _ ->
        let measured=Text_engine.measure_text ~width:(Host_interaction.measure_width offered)
          (Lazy.force engine) id text in
        Some (Text_engine.pad_size (Lui_host.store (host ())) id ~scale measured))
      ~renderer:{Lui_host.name="rich-editor-flow-test";render=(fun _ -> Bytes.empty)}
      ~width:(int_of_float (width*.scale)) ~height:(int_of_float (400.*.scale)) ~scale () in
    host_ref:=Some h;
    let model_cell=ref None and width_cell=ref None and frame_cell=ref None in
    let registry=Lui_extension.registry () in
    Logseq_el.register_all registry;Logseq_katex.register registry;Logseq_codemirror.register registry;Logseq_editor.register registry;
    let app=Lui_app.create_with_extensions (Lui_host.backend h (profile MacOS GenericHost)) registry ()
      (fun () () -> ()) (fun context _ _ ->
        reset_view_state (); Editor_state.ensure context;
        let source="A **bold title** 汉字 café 👋 with enough words to overflow the entire table column" in
        let model=Edit_model.select (Edit_model.create ~units:Edit_model.Bytes source)
          ~anchor:(String.length source) ~focus:(String.length source) in
        let model_state=Signal.state context.Lui_ui.ui_scheduler model
        and width_state=Signal.state context.Lui_ui.ui_scheduler (int_of_float width)
        and frame_state=Signal.state context.Lui_ui.ui_scheduler Edit_input.empty_frame in
        model_cell:=Some model_state;width_cell:=Some width_state;frame_cell:=Some frame_state;
        Ui_components.with_props [Ui_components.Prop.font_size "16px";
          Ui_components.Prop.line_height "24px"]
        (Ui_parts.int_prop Lui_protocol.WidthValue ~value:(reactive Fun.id (Signal.value width_state))
        (Lui_elements.column
          [Edit_view.view ~model:(Signal.value model_state) ~frame:(Signal.value frame_state)
            ~block_id:"rich-editor-flow" ~on_input:(fun event ->
              Signal.set model_state (Edit_input.handle ~route:Edit_input.no_route
                ~conduit:Edit_input.no_conduit (Signal.sample (Signal.value model_state)) event))
            ~cls:""]))) in
    Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
      ignore (Lui_app.start app);ignore (Lui_app.flush app);ignore (Lui_host.repaint h);
      let store=Lui_host.store h in
      let nodes=Lui_store.preorder store in
      let text_id value=List.find (fun id -> Lui_store.string_prop store id "text"=Some value) nodes in
      let rect id=Option.value (Lui_host.layout_rect h id)
        ~default:{Lui_scene.x=0.;y=0.;w=0.;h=0.} in
      let first=rect (text_id "A ") and bold=rect (text_id "bold title") in
      expect "Rich editor fragments must follow source order on the same first baseline"
        (abs_float (first.y-.bold.y)<0.6*.scale
         && first.x+.first.w<=bold.x+.0.6*.scale);
      let natural,_=Text_engine.measure_text (Lazy.force engine) (text_id "bold title") "bold title" in
      let line_id=List.find (fun id -> Lui_store.string_prop store id "style-class"=Some "ed-line") nodes in
      let tail_id=List.find (fun id -> match Lui_store.string_prop store id "text" with
        | Some value -> String.starts_with ~prefix:" 汉字" value | None -> false) nodes in
      let tail=Option.get (Lui_store.string_prop store tail_id "text") in
      let visible="A bold title" ^ tail in
      let paragraph=Host_platform.Text.layout_spans ~width
        ~line_height:24. (Text_engine.font_of store line_id)
        [{Host_platform.Text.text=visible;
          style={Host_platform.Text.default_style with
            sfont=Some (Text_engine.font_of store (text_id "bold title"))};range=(2,12)}] in
      let expected=Host_platform.Text.caret_rect paragraph 13 in
      let line=rect line_id in
      let reference=List.hd (Host_platform.Text.selection_rects paragraph (2,12)) in
      let expected_bold=Lui_scene.rect_snap {Lui_scene.x=line.x+.reference.rx*.scale;
        y=line.y+.reference.ry*.scale;w=reference.rw*.scale;h=reference.rh*.scale} in
      expect (Printf.sprintf "A narrow rich editor must preserve its shaped and edge-rounded bold span: width=%.0f scale=%.0f allocated=%.3f natural=%.3f expected=%.3f"
        width scale bold.w natural expected_bold.w)
        (abs_float (bold.x-.expected_bold.x)<0.01 && abs_float (bold.w-.expected_bold.w)<0.01
         && bold.h<=30.*.scale);
      let env:Host_requests.env={store;ui=Lui_window.Ui.create ();rects=Lui_window.Rects.create ();
        rect_of=rect;scale=(fun () -> scale);measure=Text_engine.measure_text (Lazy.force engine);
        image_size_of = (fun _ -> None);
        text_layout=(fun id text -> Text_engine.text_layout (Lazy.force engine) id (rect id) text);
        text_flow=(fun id -> Text_engine.flow_surface (Lazy.force engine) id (rect id));
        apply_batch=(fun _ -> ());apply_actions=(fun _ -> ());set_ime_rect=(fun _ -> ());
        focused_text_input=(fun _ -> ());repaint=(fun () -> ());
        toggle_native_performance=(fun () -> failwith "Unexpected performance toggle")} in
      let context=Option.get (Host_requests.ed_ctx env "rich-editor-flow") in
      let caret_env = {env with ui=Lui_window.Ui.create ()} in
      ignore (Lui_window.Ui.set_focused caret_env.ui store context.sink);
      let editor = Option.get (Lui_store.parent store context.sink) in
      let unplaced = {caret_env with
        rect_of=(fun id -> if id=editor then Lui_window.Rects.zero else rect id);
        text_flow=(fun _ -> failwith "Shaped a caret before the editor had layout")} in
      expect "The native IME anchor must wait for the editor box"
        (Host_requests.laid_out_editor_caret unplaced = None);
      expect "The native IME anchor must resolve after layout"
        (match Host_requests.laid_out_editor_caret caret_env with
         | Some box -> box.h > 0.
         | None -> false);
      let actual_x,actual_y,_=Host_requests.caret_rect env context 17 in
      expect "A rich-text continuation must use the remaining first-line width across style boundaries"
        (abs_float ((actual_x+.context.ox-.line.x)/.scale-.expected.rx)<1.
         && abs_float ((actual_y+.context.oy-.line.y)/.scale-.expected.ry)<1.);
      expect "A rich-text paragraph must use its shared shaped line height without an extra caret-pad line"
        (abs_float (line.h/.scale-.paragraph.lay_height)<1.);
      expect "Native rich editing must retain bold text geometry"
        (Option.value (Text_engine.inherited_weight store (text_id "bold title"))
          ~default:400>=600);
      List.iter (fun id ->
        match Lui_store.string_prop store id "style-class" with
        | Some classes when List.mem "ed-hidden" (String.split_on_char ' ' classes) ->
            let hidden=rect id in
            expect "Concealed rich-text delimiters must consume no native layout or ink"
              (hidden.w=0. && hidden.h=0.)
        | _ -> ()) nodes;
      let source="汉字 **café 👋** tail" and display="汉字 café 👋 tail" in
      let model=Edit_model.select (Edit_model.create ~units:Edit_model.Bytes source)
        ~anchor:(String.length source) ~focus:(String.length source) in
      Signal.set (Option.get !model_cell) model;
      Signal.set (Option.get !width_cell) (int_of_float width/2);
      ignore (Lui_app.flush app);ignore (Lui_host.repaint h);
      let context=Option.get (Host_requests.ed_ctx env "rich-editor-flow") in
      let root=context.groups.(0).group_node in
      let root_rect=rect root in
      let font=Text_engine.font_of store root in
      let bold_font=Host_platform.Text.create ~families:["Inter"] ~size:16. ~weight:700 () in
      let paragraph=Host_platform.Text.layout_spans ~width:(width/.2.) ~line_height:24. font
        [{Host_platform.Text.text=display;range=(7,17);
          style={Host_platform.Text.default_style with sfont=Some bold_font}}] in
      expect "A live text and width change must remeasure the whole rich paragraph"
        (abs_float (root_rect.h/.scale-.paragraph.lay_height)<1.);
      let raw_offset displayed=if displayed<7 then displayed
        else if displayed<17 then displayed+2 else displayed+4 in
      Array.iter (fun displayed ->
        let raw=raw_offset displayed in
        let x,y,height=Host_requests.caret_rect env context raw in
        let caret=Host_platform.Text.caret_rect paragraph displayed in
        expect (Printf.sprintf "A Unicode caret must match the updated paragraph: width=%.0f scale=%.0f raw=%d"
          width scale raw)
          (abs_float ((x+.context.ox-.root_rect.x)/.scale-.caret.rx)<1.
           && abs_float ((y+.context.oy-.root_rect.y)/.scale-.caret.ry)<1.);
        let px=int_of_float (Float.round x) and py=int_of_float (Float.round (y+.height/.2.)) in
        let reference=Host_platform.Text.hit_test paragraph
          ((float px+.context.ox-.root_rect.x)/.scale,
           (float py+.context.oy-.root_rect.y)/.scale) in
        expect "Unicode pointer hits must map shaped offsets back across concealed markup"
          (Host_requests.offset_at env context px py=raw_offset reference))
        (Host_platform.Text.graphemes display);
      let ranges=Host_requests.line_ranges env context |> String.split_on_char ';'
        |> List.map (fun line -> match String.split_on_char ',' line with
          | [first;last] -> int_of_string first,int_of_string last
          | _ -> failwith "Malformed visual line range") in
      expect "Visual line ranges must cover the edited source through its exact end"
        (List.length ranges=Array.length paragraph.lay_lines
         && fst (List.hd ranges)=0 && snd (List.hd (List.rev ranges))=String.length source);
      let rec disjoint=function
        | (_,last)::((first,_)::_ as rest) -> last<=first && disjoint rest
        | _ -> true in
      expect "Wrapped source line ranges must not overlap at hidden delimiters" (disjoint ranges);
      if Sys.win32 && scale = 1. && width = 338. then begin
        let source = String.concat " " (List.init 30 (fun _ -> "alphabet")) in
        let model_state = Option.get !model_cell in
        Signal.set model_state (Edit_model.create ~units:Edit_model.Bytes source);
        ignore (Lui_app.flush app); ignore (Lui_host.repaint h);
        let ctx = Option.get (Host_requests.ed_ctx env "rich-editor-flow") in
        let surface = Option.get (env.text_flow ctx.groups.(0).group_node) in
        let lines = surface.surface_layout.lay_lines in
        let edge = lines.(0).ll_line.stop in
        check "The pointer fixture must have a shared soft-wrap offset"
          (edge > 0 && edge = lines.(1).ll_line.start);
        let tail_x, tail_y, height = Host_requests.caret_rect ~upstream:true env ctx edge in
        let head_x, head_y, _ = Host_requests.caret_rect env ctx edge in
        let tail = ctx.ox +. tail_x +. 2., ctx.oy +. tail_y +. height /. 2. in
        let head = ctx.ox +. head_x -. 2., ctx.oy +. head_y +. height /. 2. in
        let editor = Option.get (Lui_store.parent store ctx.sink) in
        let pointer = Host_requests.editor_pointer () in
        let dispatch input =
          let actions = Option.get (Host_requests.handle_editor_pointer env pointer ~path:[editor] input) in
          List.iter (function
            | Lui_window.Dispatch event -> ignore (Lui_app.dispatch_event app event)
            | Lui_window.Focus_changed _ -> ()
            | _ -> failwith "Unexpected editor pointer action") actions;
          ignore (Lui_app.flush app); ignore (Lui_host.repaint h) in
        let check_hit label expected_y =
          let model = Signal.sample (Signal.value model_state) in
          let _, y, _ = Host_requests.model_caret_rect env ctx model.Edit_model.caret in
          check label (model.caret = edge && abs_float (y -. expected_y) < 0.01) in
        let x, y = tail in
        dispatch (Lui_window.Input.Button_down (x,y,Left,1,Lui_window.Input.mods_none));
        check_hit "Clicking the soft-wrap tail must keep the caret on its row" tail_y;
        let x, y = head in
        dispatch (Lui_window.Input.Move (x,y));
        check_hit "Dragging to the next row at the same offset must move the caret there" head_y;
        dispatch (Lui_window.Input.Button_up (x,y,Left,Lui_window.Input.mods_none))
      end;
      List.iter (fun source ->
        let ending=String.length source in
        let model=Edit_model.select (Edit_model.create ~units:Edit_model.Bytes source)
          ~anchor:ending ~focus:ending in
        Signal.set (Option.get !model_cell) model;
        ignore (Lui_app.flush app);ignore (Lui_host.repaint h);
        let context=Option.get (Host_requests.ed_ctx env "rich-editor-flow") in
        let x,y,height=Host_requests.caret_rect env context ending in
        let hit=Host_requests.offset_at env context
          (int_of_float (x+.40.*.scale)) (int_of_float (y+.height/.2.)) in
        expect (Printf.sprintf "A click after the last word must reach exact source EOF: %S hit=%d end=%d"
          source hit ending) (hit=ending);
        let line_count=1+String.fold_left (fun n c -> if c='\n' then n+1 else n) 0 source in
        expect "Empty logical lines must retain a full-height caret row"
          (Array.length context.groups=line_count
           && abs_float (Host_requests.scroll_height env context/.scale-.float line_count*.24.)<1.))
        ["";"**bold**";"hello\n\nworld";"\n"];
      let image = "![image](../assets/fixture.png)" in
      let source = "before\n" ^ image ^ "\nafter" in
      let after = 8 + String.length image in
      Signal.set (Option.get !model_cell)
        (Edit_model.select (Edit_model.create ~units:Edit_model.Bytes source)
           ~anchor:(after + 2) ~focus:(after + 2));
      ignore (Lui_app.flush app);ignore (Lui_host.repaint h);
      let context = Option.get (Host_requests.ed_ctx env "rich-editor-flow") in
      let fragment_env = {env with text_flow = (fun _ -> None)} in
      let ranges = Host_requests.line_ranges fragment_env context in
      expect ("Fragment line ranges must cover the collapsed image's full source: " ^ ranges)
        (ranges = Printf.sprintf "0,6;7,%d;%d,%d"
           (after - 1) after (String.length source));
      let first="A **bold title** 汉字 café 👋 with enough words to overflow the entire table column" in
      let source = "$hello$" in
      let ending = String.length source in
      let model = Edit_model.select (Edit_model.create ~units:Edit_model.Bytes source)
        ~anchor:ending ~focus:ending in
      Signal.set (Option.get !model_cell) model;
      ignore (Lui_app.flush app); ignore (Lui_host.repaint h);
      let context = Option.get (Host_requests.ed_ctx env "rich-editor-flow") in
      let pill = rect context.nodes.(0) in
      let x, _, _ = Host_requests.caret_rect env context ending in
      expect "The native caret after a collapsed formula must clear its right padding"
        (abs_float (x +. context.ox -. (pill.x +. pill.w)) < 1.);
      let source=first ^ "\ncode `x` tail" in
      let model=Edit_model.select (Edit_model.create ~units:Edit_model.Bytes source)
        ~anchor:(String.length source) ~focus:(String.length source) in
      Signal.set (Option.get !model_cell) model;
      ignore (Lui_app.flush app);ignore (Lui_host.repaint h);
      let context=Option.get (Host_requests.ed_ctx env "rich-editor-flow") in
      let root=context.groups.(0).group_node in
      let paragraph=Host_platform.Text.layout_spans ~width:(width/.2.) ~line_height:24.
        (Text_engine.font_of store root)
        [{Host_platform.Text.text="A bold title 汉字 café 👋 with enough words to overflow the entire table column";
          range=(2,12);style={Host_platform.Text.default_style with sfont=Some bold_font}}] in
      let expected=Host_platform.Text.caret_rect paragraph 13 and root_rect=rect root in
      let x,y,_=Host_requests.caret_rect env context 17 in
      expect "An inline widget in another logical line must not change a shaped paragraph's caret"
        (abs_float ((x+.context.ox-.root_rect.x)/.scale-.expected.rx)<1.
         && abs_float ((y+.context.oy-.root_rect.y)/.scale-.expected.ry)<1.);
      List.iter (fun prefix ->
        let source=prefix ^ " with enough words to overflow the entire table column 汉字 café 👋" in
        let model=Edit_model.select (Edit_model.create ~units:Edit_model.Bytes source)
          ~anchor:(String.length source) ~focus:(String.length source) in
        Signal.set (Option.get !model_cell) model;
        Signal.set (Option.get !width_cell) (int_of_float width);
        ignore (Lui_app.flush app);ignore (Lui_host.repaint h);
        let context=Option.get (Host_requests.ed_ctx env "rich-editor-flow") in
        let _,first_y,_=Host_requests.caret_rect env context 0 in
        let _,tail_y,_=Host_requests.caret_rect env context (String.length prefix+1) in
        expect (Printf.sprintf "Inline box padding must preserve continuous first-line text: %S width=%.0f scale=%.0f"
          prefix width scale) (abs_float (tail_y-.first_y)<1.*.scale);
        if width=338. then
          expect "The 338-point inline code/highlight fixture must retain the Web two-line height"
            (abs_float (Host_requests.scroll_height env context/.scale-.48.)<1.);
        let group=context.groups.(0) in
        let surface=Option.get (env.text_flow group.group_node) in
        let word=if prefix="A `code`" then "code" else "marked" in
        let index=Option.get (Array.find_index (fun node ->
          Lui_store.string_prop store node "text"=Some word) context.nodes) in
        let first,last=context.runs.(index) in
        let projection=Hashtbl.find surface.surface_ranges context.nodes.(index) in
        expect "Inline padding must belong to the source span without adding source characters"
          (projection.flow_lo<projection.content_lo
           && projection.content_hi<projection.flow_hi
           && Host_requests.source_offset context group surface ~bias:`Hit projection.flow_lo=first
           && Host_requests.source_offset context group surface ~bias:`Hit (projection.content_hi+3)=last);
        let expected_padding=if word="code" then 5. else 4. in
        let left=Host_platform.Text.caret_rect surface.surface_layout projection.flow_lo
        and content=Host_platform.Text.caret_rect surface.surface_layout projection.content_lo in
        expect "Inline code/highlight must retain exact leading padding in the shared paragraph"
          (abs_float (content.rx-.left.rx-.expected_padding)<0.01);
        let pointer=Host_requests.editor_pointer () in
        let editor=Option.get (Lui_store.parent store context.sink) in
        let dispatch input path =
          match Host_requests.handle_editor_pointer env pointer ~path input with
          | None -> false
          | Some actions ->
            List.iter (function Lui_window.Dispatch event -> ignore (Lui_app.dispatch_event app event)
              | Lui_window.Focus_changed _ -> ()
              | _ -> failwith "Unexpected rich-editor pointer action") actions;
            ignore (Lui_app.flush app);ignore (Lui_host.repaint h);true in
        let px=(surface.surface_x+.left.rx*.scale+.1.)/.scale
        and py=(surface.surface_y+.(left.ry+.12.)*.scale)/.scale in
        expect "A real primary-button event in inline padding must enter the rich-editor input route"
          (dispatch (Lui_window.Input.Button_down (px,py,Left,1,Lui_window.Input.mods_none))
            [context.nodes.(index);editor]);
        expect "A primary-button event must move the model caret from EOF to the inline source start"
          ((Signal.sample (Signal.value (Option.get !model_cell))).Edit_model.caret=first);
        ignore (dispatch (Lui_window.Input.Button_up (px,py,Left,Lui_window.Input.mods_none)) []);
        Signal.set (Option.get !model_cell) model;
        ignore (Lui_app.flush app);ignore (Lui_host.repaint h);
        let root_rect=rect group.group_node in
        let valid=Host_platform.Text.graphemes source in
        Array.iter (fun (line:Host_platform.Text.line_layout) ->
          for x=0 to int_of_float width do
            let px=int_of_float (root_rect.x+.float x*.scale-.context.ox)
            and py=int_of_float (root_rect.y+.(line.ll_top+.12.)*.scale-.context.oy) in
            let offset=Host_requests.offset_at env context px py in
            expect "Every inline-box pointer hit must map to a complete source grapheme"
              (Array.mem offset valid)
          done) surface.surface_layout.lay_lines;
        let model=Edit_model.select model ~anchor:(first+1) ~focus:(first+1) in
        Signal.set (Option.get !model_cell) model;
        ignore (Lui_app.flush app);ignore (Lui_host.repaint h);
        let context=Option.get (Host_requests.ed_ctx env "rich-editor-flow") in
        expect "Revealing inline delimiters must preserve paragraph composition"
          (Option.is_some (env.text_flow context.groups.(0).group_node));
        let x,y,height=Host_requests.caret_rect env context (first+1) in
        expect "A caret inside revealed inline markup must round-trip through the painted paragraph"
          (Host_requests.offset_at env context (int_of_float (Float.round x))
            (int_of_float (Float.round (y+.height/.2.)))=first+1);
        let point off =
          let context=Option.get (Host_requests.ed_ctx env "rich-editor-flow") in
          let x,y,height=Host_requests.caret_rect env context off in
          (x+.context.ox)/.scale,(y+.context.oy+.height/.2.)/.scale in
        let px,py=point (first+1) in
        expect "Native double-click must reach the rich-editor word selection event"
          (dispatch (Lui_window.Input.Button_down (px,py,Left,2,Lui_window.Input.mods_none)) [editor]);
        let selected=Signal.sample (Signal.value (Option.get !model_cell)) in
        expect "Native double-click must select exactly the code/highlight word"
          (selected.Edit_model.anchor=Some first && selected.caret=last);
        ignore (dispatch (Lui_window.Input.Button_up (px,py,Left,Lui_window.Input.mods_none)) []);
        ignore (dispatch (Lui_window.Input.Button_down (px,py,Left,1,Lui_window.Input.mods_none)) [editor]);
        let ex,ey=point (String.length source) in
        expect "Rich-editor drag selection must remain captured outside its original glyph"
          (dispatch (Lui_window.Input.Move (ex+.40.,ey)) []);
        let selected=Signal.sample (Signal.value (Option.get !model_cell)) in
        expect "Native drag must extend from the pressed source position to exact Unicode EOF"
          (selected.Edit_model.anchor=Some (first+1) && selected.caret=String.length source);
        expect "A rich-editor release must end pointer capture"
          (dispatch (Lui_window.Input.Button_up (ex,ey,Left,Lui_window.Input.mods_none)) []
           && not (dispatch (Lui_window.Input.Move (px,py)) []));
        expect "Secondary buttons and overlaid controls must not collapse rich-editor selection"
          (not (dispatch (Lui_window.Input.Button_down (px,py,Right,1,Lui_window.Input.mods_none)) [editor])
           && not (dispatch (Lui_window.Input.Button_down (px,py,Left,1,Lui_window.Input.mods_none)) [])
           && (Signal.sample (Signal.value (Option.get !model_cell)))=selected);
        let context=Option.get (Host_requests.ed_ctx env "rich-editor-flow") in
        let surface=Option.get (env.text_flow context.groups.(0).group_node) in
        let lo=Host_requests.display_offset context surface (Host_requests.run_of_off context (first+1)) (first+1)
        and hi=Host_requests.display_offset context surface (Host_requests.run_of_off context (String.length source))
          (String.length source) in
        let expected=Host_platform.Text.selection_rects surface.surface_layout (lo,hi) in
        let previous_op= !Host.host_op in
        Fun.protect ~finally:(fun () -> Host.host_op:=previous_op) (fun () ->
          Host.host_op:=(fun op payload ->
            if op<>"dom-op" then failwith ("Unexpected editor measurement: " ^ op);
            let boundary=String.index payload '\n' in
            Host_requests.dom_op env (String.sub payload 0 boundary)
              (String.sub payload (boundary+1) (String.length payload-boundary-1)));
          let editing = Editor_state.mk_editing ~uuid:"rich-editor-flow"
            ~buffer:selected.Edit_model.source ~scope:"main" ~base:selected.source () in
          Editor_state.set_silent (fun state -> {state with editing=Some {editing with model=selected}});
          Logseq_editor.invalidate "rich-editor-flow";
          let conduit=Option.get (Logseq_editor.conduit "rich-editor-flow") in
          for _=1 to 4 do ignore (Edit_input.measure conduit selected);Host.drain () done;
          let frame=Edit_input.measure conduit selected in
          Host.drain ();
          let caret=Option.get frame.caret in
          expect "The editor conduit must expose logical caret height at every display scale"
            (abs_float (float caret.h-.24.)<1.);
          ignore (conduit.caret_rect (first+1));Host.drain ();
          let start=Option.get (conduit.caret_rect (first+1)) in
          ignore (conduit.offset_at ~x:start.x ~y:(start.y+start.h/2));Host.drain ();
          expect "Logical conduit coordinates must round-trip into native source hit testing"
            (conduit.offset_at ~x:start.x ~y:(start.y+start.h/2)=Some (first+1));
          expect "A wrapped source selection must paint every selected visual row"
            (List.length frame.selection=List.length expected);
          let reversed=Edit_model.select selected ~anchor:selected.caret ~focus:(Option.get selected.anchor) in
          expect "Reversing a wrapped selection must preserve its painted range"
            ((Edit_input.measure conduit reversed).selection=frame.selection);
          let collapsed=Edit_model.select selected ~anchor:selected.caret ~focus:selected.caret in
          expect "Collapsing selection must remove every background rectangle immediately"
            ((Edit_input.measure conduit collapsed).selection=[]);
          Signal.set (Option.get !frame_cell) frame;
          ignore (Lui_app.flush app);ignore (Lui_host.repaint h);
          let bars=List.filter (fun node -> Lui_store.string_prop store node "style-class"=Some "ed-sel")
            (Lui_store.preorder store) in
          expect "Every measured selection rectangle must mount a native background view"
            (List.length bars=List.length expected);
          if List.length bars=List.length expected then
            List.iter2 (fun node (expected:Host_platform.Text.rect) ->
              let actual=rect node in
              let wanted=Lui_scene.rect_snap {Lui_scene.x=surface.surface_x+.expected.rx*.scale;
                y=surface.surface_y+.expected.ry*.scale;w=expected.rw*.scale;h=expected.rh*.scale} in
              expect (Printf.sprintf "Native selection must align with paragraph ink: width=%.0f scale=%.0f actual=%.1f,%.1f %.1fx%.1f expected=%.1f,%.1f %.1fx%.1f"
                width scale actual.x actual.y actual.w actual.h wanted.x wanted.y wanted.w wanted.h)
                (abs_float (actual.x-.wanted.x)<=scale && abs_float (actual.y-.wanted.y)<=scale
                 && abs_float (actual.w-.wanted.w)<=scale && abs_float (actual.h-.wanted.h)<=scale)) bars expected;
          Signal.set (Option.get !frame_cell) Edit_input.empty_frame;
          ignore (Lui_app.flush app);ignore (Lui_host.repaint h);
          let runs=Option.get (Lui_store.prop store context.sink "runs") in
          Fun.protect ~finally:(fun () ->
            Lui_store.apply_op store (SetExtensionProp (context.sink,"runs",runs))) (fun () ->
            Lui_store.apply_op store (SetExtensionProp (context.sink,"runs",StringValue ""));
            let incomplete=Option.get (Host_requests.ed_ctx env "rich-editor-flow") in
            expect "A selection query during a run remount must return no data until source spans arrive"
              (try Host_requests.selection_rects env incomplete (first+1,String.length source)=[]
               with Invalid_argument _ -> false))))
        ["A `code`";"A ==marked=="]))
      [180.;338.;600.]) [1.;2.];
  List.iter prerr_endline (List.rev !failures);
  check "Native rich editor fragments flow and conceal delimiters" (!failures=[]);
  print_endline "native rich editor fragment flow: OK")

let () = with_test_entry (fun () ->
  let module A = Lui_window.Assembly in
  let module W = Lui_window in
  let failures = ref [] in
  let expect message condition = if not condition then failures:=message::!failures in
  let previous_worker = !Runtime.worker and previous_model = !Runtime.read_model
  and previous_flush = !Runtime.app_flush
  and previous_element_by_id = !fixture_element_by_id
  and previous_overlays = !Properties_state.view_overlays_state
  and previous_dialog = !Properties_dialog.current
  and previous_dialog_signal = !Properties_dialog.current_sig in
  let map fields = Wire.Map (List.map (fun (key,value) -> Wire.Keyword key,value) fields) in
  let choice = map ["db/id",Wire.Int 202;"block/title",Wire.String "High"] in
  let property = map ["db/ident",Wire.Keyword "logseq.property/priority";
    "block/title",Wire.String "Priority";"logseq.property/type",Wire.Keyword "default";
    "property/closed-values",Wire.List [choice]] in
  Runtime.worker:=Some {Worker_client.invoke_fn=(fun name _ ->
    Js.Promise.resolve (match name with
      | "thread-api/pull" | "thread-api/entity" -> map ["block/tags",Wire.List []]
      | _ -> failwith ("Unexpected empty-property fixture request: "^name)));
    on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
  Runtime.read_model:=(fun () -> {Model.initial with repo=Some "empty-property-fixture"});
  Fun.protect ~finally:(fun () -> Runtime.worker:=previous_worker;
    Runtime.read_model:=previous_model;Runtime.app_flush:=previous_flush;
    fixture_element_by_id:=previous_element_by_id;
    Properties_state.view_overlays_state:=previous_overlays;
    Properties_dialog.current:=previous_dialog;Properties_dialog.current_sig:=previous_dialog_signal) (fun () ->
    List.iter (fun scale ->
      List.iter (fun (table,value,shown,dashed) ->
        let surface = A.create ~layout:(module Lui_layout) ~scale_cell:(ref scale)
          ~text:{measure=(fun _ text -> float_of_int (String.length text)*.7.*.scale,20.*.scale);
            text_ops=(fun _ _ _ _ -> []);hit_text=(fun _ _ ~lx:_ ~ly:_ ~lw:_ ~lh:_ -> 0);
            caret_ops=(fun _ _ ~lw:_ ~lh:_ ->
              {W.Ui.c_before=Fun.id;c_after=Fun.id;c_up=Fun.id;c_down=Fun.id;
               c_rect=(fun _ -> 0.,0.,20.*.scale)})}
          ~renderer:{Lui_host.name="empty-property-test";render=(fun _ -> Bytes.empty)}
          ~width:(int_of_float (800.*.scale)) ~height:(int_of_float (600.*.scale)) () in
        Lui_host.set_reduced_motion (A.host surface) true;
        Properties_state.view_overlays_state:=None;
        Properties_dialog.current:=None;Properties_dialog.current_sig:=None;
        let app = Lui_app.create (A.backend surface (profile MacOS GenericHost)) ()
          (fun () () -> ()) (fun context _ _ ->
            let cell = if table then
              let inst = Views_state.make ~sched:context.Lui_ui.ui_scheduler
                ~kind:(Views_state.KTagPage "tag") ~feature:"empty-property" ~owner:Wire.Nil in
              let column : Views_state.column = {c_id="logseq.property/priority";
                c_name="Priority";c_type="default";c_prop=Some property;
                c_disable_hide=false;c_many=false} in
              let blk = map ["db/id",Wire.Int 100;"logseq.property/priority",value] in
              let item = Signal.constant context.Lui_ui.ui_scheduler ("empty-property-owner", blk) in
              Views_table.item_cell ~reuse:false ~group_key:None inst item column
            else Properties_value.view ~hover:None
              {owner_key="empty-property-panel";jump_owner=Jump_state.owner ~scope:"main" ~container:("empty-property-panel");block_uuid="empty-property-owner";
               block_id=Some 100;refresh=(fun () -> ());is_page=false;class_schema=false}
              (map ["property",property;"property-id",Wire.Keyword "logseq.property/priority";
                "value",value]) in
            Lui_elements.column ~width:180 [cell; Properties_view.overlays]) in
        Runtime.app_flush:=(fun () -> ignore (Lui_app.flush app));
        Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
          ignore (Lui_app.start app);
          let store = A.store surface in
          let by_id identifier =
            Option.map (fun node ->
              let base = Ui_dom_native.el_of (Js.Json.JObject []) in
              {base with Ui_services.attr=(fun name -> if name="id" then Some identifier else None);
                connected=(fun () -> Lui_store.mem store node);
                rect_pending=(fun () -> false);
                rect=(fun () -> let r=W.Rects.get (A.rects surface) node in
                  r.x/.scale,r.y/.scale,r.w/.scale,r.h/.scale)})
              (List.find_opt (fun node -> Lui_store.string_prop store node "accessibility-identifier"=Some identifier)
                (Lui_store.preorder store)) in
          fixture_element_by_id:=by_id;
          let refresh () =
            for _=1 to 3 do
              Host.drain ();ignore (Lui_app.flush app);ignore (A.store_changed surface);ignore (A.repaint surface)
            done in
          let apply actions = List.iter (function W.Dispatch event -> ignore (Lui_app.dispatch_event app event) | _ -> ()) actions;refresh () in
          refresh ();
          let ids () = Lui_store.preorder store in
          let trigger = List.find (fun id -> Lui_store.kind store id="button"
            && Lui_store.string_prop store id "style-class"=Some "pv-closed-value") (ids ()) in
          let text = List.filter_map (fun id ->
            if Lui_store.kind store id="text" then Lui_store.string_prop store id "text" else None) (ids ()) in
          expect "A missing closed value must not display its accessibility placeholder"
            (String.concat "" text=shown);
          expect "Panel and explicit-placeholder values must retain their dashed affordance"
            (List.exists (fun id -> Lui_store.string_prop store id "name"=Some "app:line-dashed"
              || Lui_store.string_prop store id "icon"=Some "app:line-dashed") (ids ())=dashed);
          expect "A blank closed-value trigger must keep an accessible name"
            (Lui_store.string_prop store trigger "accessibility-label"=Some (if shown="" then I18n.t "ui/empty" else shown));
          let r = W.Rects.get (A.rects surface) trigger in
          expect "A blank closed-value trigger must fill its value column and keep a 24-point hit height"
            (r.w>=(if table then 163. else 179.)*.scale && abs_float (r.h-.24.*.scale)<0.1);
          let x,y = (r.x+.r.w/.2.)/.scale,(r.y+.r.h/.2.)/.scale in
          apply (A.handle surface (W.Input.Button_down (x,y,W.Input.Left,1,W.Input.mods_none)));
          apply (A.handle surface (W.Input.Button_up (x,y,W.Input.Left,W.Input.mods_none)));
          let popups () = List.filter (fun id -> Lui_store.kind store id="popover") (ids ()) in
          expect "Clicking an empty property must open its chooser" (List.length (popups ())=1);
          expect "An empty property chooser must focus its search field"
            (Lui_store.kind store (W.Ui.focused (A.ui surface))="text-field");
          apply (A.handle surface (W.Input.Key_down (W.Input.Escape,W.Input.mods_none,false)));
          expect "Escape must close the empty property chooser" (popups ()=[]);
          expect "Escape must return focus to the empty property trigger"
            (W.Ui.focused (A.ui surface)=trigger)))
        [true,Wire.Nil,"",false;false,Wire.Nil,"",true;
         true,Wire.Keyword "logseq.property/empty-placeholder","",true;
         true,map ["db/ident",Wire.Keyword "logseq.property/empty-placeholder";
           "block/title",Wire.String "Empty"],"",true;
         true,choice,"High",false]) [1.;2.]);
  List.iter prerr_endline (List.rev !failures);
  check "Native empty property presentation and focus" (!failures=[]);
  print_endline "native empty property presentation and focus: OK")

let () =
  let module U = Lui_window.Ui in
  let module I = Lui_window.Input in
  let failures = ref [] in
  let expect message condition = if not condition then failures:=message::!failures in
  let previous_accent = !Theme_vars.accent and previous_mode = !Theme_vars.mode in
  Fun.protect ~finally:(fun () -> Theme_vars.set_accent previous_accent;
    Theme_vars.set_dark (previous_mode=Lui_theme.Dark)) (fun () ->
    List.iter (fun (mode,dark) ->
      let snapshot = Ui_theme.snapshot mode in
      Theme_vars.install_snapshot (Yojson.Safe.to_string (`Assoc
        ["mode",`String (if dark then "dark" else "light");
         "vars",`Assoc (List.map (fun (key,value) -> key,`String value) snapshot.vars)]));
      Theme_vars.set_dark dark;
      List.iter (fun accent ->
        if accent<>"" then begin
          Theme_vars.set_accent accent;
          let label = (if dark then "dark/" else "light/")^accent in
          let foreground = Theme_vars.color_of "var(--ls-primary-text-color)"
          and selection = Theme_vars.color_of "var(--ls-selection-background-color)" in
          expect ("Input foreground must resolve for "^label) (Option.is_some foreground);
          expect ("Input selection must resolve for "^label) (Option.is_some selection);
          if accent="none" then begin
            expect ("None input foreground must inherit canonical foreground: "^label)
              (foreground=Theme_vars.color_of "hsl(var(--foreground))");
            expect ("None selection must use the reference primary/20 color: "^label)
              (selection=Theme_vars.color_of "hsl(var(--primary) / 0.2)")
          end;
          let store = Lui_store.create () in
          List.iter (Lui_store.apply_op store)
            [CreateNode (1,Root);CreateNode (2,TextField);InsertChild (1,2,0);
             SetProp (2,TextValue,StringValue "A中😀B");
             SetProp (2,FontSize,StringValue "14px");SetProp (2,LineHeight,StringValue "20px")];
          let ui = U.create () in
          let scene = Lui_scene.create
            ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:512 ~h:512)
            ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:512 ~h:512) in
          Lui_scene.reset scene ~width:400 ~height:200 ~scale:1.
            ~clear:(Lui_scene.color 0 0 0 0);
          let engine = Text_engine.create ~scene:(fun () -> scene) ~scale:(fun () -> 1.)
            ~store:(fun () -> store) in
          Text_engine.bind_input engine ui;
          U.set_focused ui store 2;
          let region = Lui_scene.rect 10. 10. 200. 32. in
          let rects = Lui_window.Rects.create () in
          Hashtbl.replace rects 2 region;
          ignore (U.handle ui store rects (I.Key_down (I.Home,I.mods_none,false)));
          ignore (U.handle ui store rects (I.Key_down (I.Arrow_right,{I.mods_none with shift=true},false)));
          let painted = try
            let ops = Text_engine.control_text_ops engine ~ui ~color_of:Theme_vars.color_of
              2 region (Option.get (Theme_vars.color_of "foreground")) "A中😀B" in
            List.exists (function Lui_scene.Fill fill -> Some fill.fcolor=selection | _ -> false) ops
            with Invalid_argument _ -> false in
          expect ("Focused input selection must paint without missing-color exceptions: "^label) painted
        end) Ui_theme_css.accents) [Ui_theme.Light,false;Ui_theme.Dark,true]);
  List.iter prerr_endline (List.rev !failures);
  check "Native input selection across theme accents" (!failures=[]);
  print_endline "native input selection across theme accents: OK"

let () =
  (* dom-op set-selection-range wiring: byte offsets reach the text
     session, focusing the target and replacing the range on typing.
     Guards the regression where only select-all was applied and every
     other range was silently dropped. *)
  let previous_env = !Host_requests.env in
  let rects = Lui_window.Rects.create () in
  let store = Lui_store.create () in
  List.iter (Lui_store.apply_op store)
    [ CreateNode (1, Root); CreateNode (2, TextField); InsertChild (1, 2, 0);
      SetProp (2, TextValue, StringValue "abcdef") ];
  let ui = Lui_window.Ui.create () in
  let env : Host_requests.env = {
    store; ui; rects;
    rect_of = Lui_window.Rects.get rects; scale = (fun () -> 1.);
    measure = (fun _ _ -> 0., 0.);
    image_size_of = (fun _ -> None);
    text_flow = (fun _ -> None);
    text_layout = (fun _ _ -> failwith "Unexpected selection text layout");
    apply_batch = Lui_store.apply_batch store;
    apply_actions = (fun _ -> ());
    set_ime_rect = (fun _ -> ());
    focused_text_input = (fun _ -> ());
    toggle_native_performance = (fun () -> ());
    repaint = (fun () -> ());
  } in
  Fun.protect ~finally:(fun () -> Host_requests.env := previous_env) (fun () ->
    Host_requests.env := Some env;
    Host_requests.handle
      "dom-op\nset-selection-range\n{\"ref\":{\"node-id\":2},\"start\":2,\"end\":4}";
    check "set-selection-range focuses the target node"
      (Lui_window.Ui.focused ui = 2);
    check "set-selection-range anchors at the range start"
      (Lui_window.Ui.sel_anchor ui = 2);
    check "set-selection-range places the caret at the range end"
      (Lui_window.Ui.caret ui = 4);
    ignore (Lui_window.Ui.handle ui store rects
      (Lui_window.Input.Text_input "X"));
    check "typing replaces the selected range instead of appending"
      (Lui_window.Ui.shadow ui = "abXef");
    Host_requests.handle
      "dom-op\nset-value\n{\"ref\":{\"node-id\":2},\"value\":\"beacon café\"}";
    Host_requests.handle "dom-op\nselect\n{\"ref\":{\"node-id\":2}}";
    ignore (Lui_window.Ui.handle ui store rects
      (Lui_window.Input.Text_input "z"));
    check "typing replaces all text after the select dom-op"
      (Lui_window.Ui.shadow ui = "z"));
  print_endline "native selection dom-op wiring: OK"

let () = with_test_entry (fun () ->
  let module A = Lui_window.Assembly in
  let module W = Lui_window in
  let failures = ref [] in
  let expect message condition = if not condition then failures:=message::!failures in
  let map fields = Wire.Map (List.map (fun (key,value) -> Wire.Keyword key,value) fields) in
  let block ?(tags=[]) ?(children=[]) uuid title = map
    ["block/uuid",Wire.Uuid uuid;"block/title",Wire.String title;
     "block/tags",Wire.Set (List.map (fun id -> Wire.Int id) tags);
     "block/children",Wire.Array children] in
  let nested = block ~tags:[7] "nested-member" "Nested note child" in
  let member = block ~tags:[7] "class-member" "Table-only object" in
  let note = block ~children:[nested] "class-note" "Ordinary class note" in
  let other = block ~tags:[8] "other-tag" "Unrelated tag note" in
  let raw = Wire.Array [note;member;other] in
  let class_wire = map ["db/id",Wire.Int 7;"block/uuid",Wire.Uuid "class-page";
    "block/title",Wire.String "Fixture class"] in
  let page = {(Option.get (Decode.page_of_summary class_wire)) with Model.page_is_tag=true} in
  let previous_worker = !Runtime.worker and previous_model = !Runtime.read_model
  and previous_send = !Runtime.app_send and previous_flush = !Runtime.app_flush
  and previous_page = !Subs_state.current_page and previous_route = !Subs_state.current_route in
  let result promise =
    if promise.Js.Promise.state=Js.Promise.Pending then Host.drain ();
    match promise.Js.Promise.state with
    | Js.Promise.Resolved value -> value
    | Js.Promise.Rejected error -> raise error
    | Js.Promise.Pending -> failwith "Class membership fixture did not settle" in
  Runtime.worker:=Some {Worker_client.invoke_fn=(fun name _ ->
    Js.Promise.resolve (match name with
      | "thread-api/get-page-blocks-tree" -> raw
      | "thread-api/get-block-property-areas" -> map ["areas", Wire.Map []; "properties", Wire.Map []]
      | "thread-api/get-blocks" -> Wire.Array (List.map (fun entity -> map ["block",entity])
          [class_wire;map ["db/id",Wire.Int 8;"block/title",Wire.String "Other tag"]])
      | "thread-api/get-case-page" -> class_wire
      | "thread-api/get-render-snapshots" -> map []
      | "thread-api/get-display-properties" ->
          Wire.Map [Wire.Keyword "full-properties", Wire.List []]
      | "thread-api/get-class-properties" | "thread-api/get-bidirectional-properties" -> Wire.Array []
      | _ -> failwith ("Unexpected class-membership request: "^name)));
    on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
  Fun.protect ~finally:(fun () -> Runtime.worker:=previous_worker;
    Runtime.read_model:=previous_model;Runtime.app_send:=previous_send;
    Runtime.app_flush:=previous_flush;Subs_state.current_page:=previous_page;
    Subs_state.current_route:=previous_route;Page_delta.reset ()) (fun () ->
    let surface = A.create ~layout:(module Lui_layout) ~scale_cell:(ref 1.)
      ~text:{measure=(fun _ text -> float_of_int (String.length text)*.7.,20.);
        text_ops=(fun _ _ _ _ -> []);hit_text=(fun _ _ ~lx:_ ~ly:_ ~lw:_ ~lh:_ -> 0);
        caret_ops=(fun _ _ ~lw:_ ~lh:_ ->
          {W.Ui.c_before=Fun.id;c_after=Fun.id;c_up=Fun.id;c_down=Fun.id;
           c_rect=(fun _ -> 0.,0.,20.)})}
      ~renderer:{Lui_host.name="class-membership-test";render=(fun _ -> Bytes.empty)}
      ~width:800 ~height:600 () in
    Lui_host.set_reduced_motion (A.host surface) true;
    let registry = Lui_extension.registry () in
    Logseq_el.register_all registry;Logseq_katex.register registry;
    Logseq_codemirror.register registry;Logseq_editor.register registry;
    let app = Lui_app.create_with_extensions (A.backend surface (profile MacOS GenericHost)) registry
      {Model.initial with repo=Some "class-fixture";route=Model.Page "class-page";
        route_page=Some page} Update.apply
      (fun _ model _ -> Page.page_view_ms model) in
    Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
      Runtime.read_model:=(fun () -> Lui_app.model app);
      Runtime.app_flush:=(fun () -> ignore (Lui_app.flush app));
      Runtime.app_send:=(fun action ->
        let changed=Lui_app.send app action in ignore (Lui_app.flush app);changed);
      Subs_state.current_route:=Some (Model.Page "class-page");
      ignore (Lui_app.start app);
      let titles blocks = List.map (fun b -> b.Model.block_title) blocks in
      let visible = ["Ordinary class note";"Unrelated tag note"] in
      let loaded = result (Router.fetch_blocks page) in
      expect "Initial class loading must retain only ordinary root notes" (titles loaded.page_blocks=visible);
      Runtime.send (Action.Page_loaded loaded);
      ignore (result (Outliner_ops.refresh_page ()));
      let refreshed = Option.get (Lui_app.model app).Model.route_page in
      expect "A full class refresh must not reveal objects already shown in its table"
        (titles refreshed.page_blocks=visible);
      expect "Class membership only filters direct children, not nested note children"
        (match refreshed.page_blocks with b::_ -> titles b.Model.block_children=["Nested note child"] | [] -> false);
      ignore (A.store_changed surface);ignore (A.repaint surface);
      let store=A.store surface in
      expect "The actual class outliner must not mount its table-only object"
        (not (List.exists (fun id -> Lui_store.string_prop store id "accessibility-identifier"=
          Some "block-content-class-member") (Lui_store.preorder store)));
      let sidebar = result (Sidebar_state.fetch_blocks page) in
      expect "Sidebar class pages must use the same direct-child membership"
        (titles sidebar.page_blocks=visible);
      let normal = result (Outliner_ops.fetch_page_blocks "class-fixture" {page with page_is_tag=false}) in
      expect "Normal page loading must preserve identically tagged children"
        (titles normal=["Ordinary class note";"Table-only object";"Unrelated tag note"]);
      let h : Page_delta.helpers = {resolve=Ui_task.resolve;fill_embeds=Ui_task.resolve;
        merge_collapsed=(fun _ _ -> ());refresh_page_fields=Ui_task.resolve} in
      let apply page rev rows upsert =
        Page_delta.reset ();
        let delta = map ["rev",Wire.Int rev;
          "blocks",Wire.Map (List.map (fun (uuid,row) -> Wire.Uuid uuid,row) rows);
          "deleted",Wire.Array [];
          "children",Wire.Map [Wire.Uuid "class-page",map ["base-rev",Wire.Int 0;
            "remove",Wire.Array [];"upsert",Wire.Array (List.map (fun (uuid,order) ->
              Wire.Array [Wire.Uuid uuid;Wire.String order]) upsert)]]] in
        match result (Subs_state.promise_of_task (Page_delta.apply_to_page ~strict:false h page delta)) with
        | Page_delta.Applied p ->
            expect "A projected class delta must retain its own-commit identity" (Page_delta.is_own_commit p);p
        | _ -> failwith "Class membership delta did not apply" in
      let added = apply loaded 1 ["class-member",member;
        "new-note",block "new-note" "New ordinary note"] ["class-member","z1";"new-note","z2"] in
      expect "Membership upserts must not duplicate class objects in the outliner"
        (titles added.page_blocks=visible @ ["New ordinary note"]);
      let tagged = apply loaded 2 ["class-note",block ~tags:[7] "class-note" "Ordinary class note"] [] in
      expect "Tagging an ordinary root with its page class must remove it from the outliner"
        (titles tagged.page_blocks=["Unrelated tag note"]);
      let untagged = apply loaded 3 ["class-member",block "class-member" "Restored ordinary note"]
        ["class-member","z1"] in
      expect "An untagged object restored by membership must reappear as an ordinary note"
        (titles untagged.page_blocks=visible @ ["Restored ordinary note"]);
      let unchanged = apply loaded 4 ["class-note",block "class-note" "Updated class note"] [] in
      expect "Membership projection must preserve an unrelated root's record identity"
        (List.find (fun b -> b.Model.block_uuid=Some "other-tag") unchanged.page_blocks
         == List.find (fun b -> b.Model.block_uuid=Some "other-tag") loaded.page_blocks)));
  List.iter prerr_endline (List.rev !failures);
  check "Native class membership across loading and refresh" (!failures=[]);
  print_endline "native class membership across loading and refresh: OK")


let () = with_test_entry (fun () ->
  let failures = ref [] in
  let expect label condition = if not condition then failures:=label::!failures in
  let map fields = Wire.Map (List.map (fun (key,value) -> Wire.Keyword key,value) fields) in
  let icon kind id = map ["type",Wire.Keyword kind;"id",Wire.String id] in
  let tag ?icon:own id ident = map
    (["db/id",Wire.Int id;"block/uuid",Wire.Uuid ("tag-"^string_of_int id);
      "db/ident",Wire.Keyword ident;
      "block/title",Wire.String ident] @
     match own with None -> [] | Some value -> ["logseq.property/icon",value]) in
  let entity ?(tags=[]) ?icon:own name = map
    (["db/id",Wire.Int 99;"block/uuid",Wire.Uuid name;"block/title",Wire.String name;
      "block/tags",Wire.Set tags] @
     match own with None -> [] | Some value -> ["logseq.property/icon",value]) in
  let cases =
    ["plain",entity "plain","app:file";
     "journal",map ["block/title",Wire.String "journal";"block/journal-day",Wire.Int 20261021],"app:file";
     "raw class",entity ~tags:[tag 1 "logseq.class/Tag"] "class","app:hash";
     "raw property",entity ~tags:[tag 1 "logseq.class/Property"] "property","app:letter-p";
     "compact class",map ["page-title",Wire.String "compact";
       "tags",Wire.Array [map ["ident",Wire.String "logseq.class/Tag";"title",Wire.String "Class"]]],"app:hash";
     "custom overrides class",entity ~tags:[tag 1 "logseq.class/Tag"]
       ~icon:(icon "tabler-icon" "24Hours") "custom","app:hours-24";
     "custom emoji",entity ~icon:(icon "emoji" "smile") "emoji","emoji:smile";
     "inherited order",entity ~tags:[tag ~icon:(icon "tabler-icon" "Star") 20 "user.class/Later";
       tag ~icon:(icon "tabler-icon" "24Hours") 10 "user.class/First"] "inherited","app:hours-24";
     "class beats inherited",entity ~tags:[tag ~icon:(icon "tabler-icon" "Star") 1 "logseq.class/Tag"] "class","app:hash";
     "property beats inherited",entity ~tags:[tag ~icon:(icon "tabler-icon" "Star") 1 "logseq.class/Property"] "property","app:letter-p"] in
  let heading_page = Option.get (Decode.page_of_summary (entity "heading")) in
  let changed_heading = Option.get (Decode.page_of_summary
    (entity ~tags:[tag ~icon:(icon "tabler-icon" "Star") 10 "user.class/Heading"] "heading")) in
  let model page = {Model.initial with route=Model.Page "heading";route_page=Some page} in
  expect "Inherited icon changes must invalidate the retained page heading"
    (not (Page.top_eq (model heading_page) (model changed_heading)));
  expect "Property classification must invalidate the retained page heading"
    (not (Page.top_eq (model heading_page) (model {heading_page with page_is_property=true})));
  let previous_worker = !Runtime.worker and previous_model = !Runtime.read_model
  and previous_repo = !Sidebar_state.loaded_repo and previous_key = !Sidebar_state.last_page_key
  and previous_sidebar_model = !Sidebar_state.model_signal in
  Fun.protect ~finally:(fun () -> Runtime.worker:=previous_worker;Runtime.read_model:=previous_model;
    Sidebar_state.loaded_repo:=previous_repo;Sidebar_state.last_page_key:=previous_key;
    Sidebar_state.model_signal:=previous_sidebar_model)
    (fun () -> List.iter (fun scale -> List.iter (fun recent ->
      let payload = ref (Wire.Array []) in
      Runtime.worker:=Some {Worker_client.invoke_fn=(fun name _ ->
        if name="thread-api/get-favorite-pages" || name="thread-api/get-recent-pages"
        then Js.Promise.resolve !payload else failwith ("Unexpected icon request: "^name));
        on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
      let store = Lui_store.create () and sidebar = ref None in
      let backend = {backend_profile=profile MacOS GenericHost;
        apply_batch=(fun batch -> Lui_store.apply_batch store batch;true)} in
      let registry = Lui_extension.registry () in
      Logseq_el.register_all registry;Logseq_katex.register registry;
      Logseq_codemirror.register registry;Logseq_editor.register registry;
      let app = Lui_app.create_with_extensions backend registry
        {Model.initial with repo=Some "icon-fixture";phase=Model.Ready}
        (fun model (_ : Action.t) -> model)
        (fun ctx model_signal _ ->
          Sidebar_state.model_signal:=Some model_signal;
          let state value = Signal.state ctx.Lui_ui.ui_scheduler value in
          let st : Sidebar_state.t =
            {favorites=state [];home_page=state None;favorite_drop=state None;recents=state [];nav_checked=state [];nav_tag_uuids=state [];
             items=state [];block_sources=Hashtbl.create 8;open_menu=state "";groups_collapsed=state [];
             left_width=state 246.;right_fraction=state 0.3;viewport_w=state 800.;
             restored_repo=ref None;restoring=ref true;history_repo=ref None;history_state=ref None} in
          sidebar:=Some st;
          let items = Signal.value (if recent then st.recents else st.favorites) in
          Lui_elements.column ~width:240
            [Left_sidebar_view.content_group st ~key:"node-icons" ~class_:"favorites"
               ~label:"sidebar/favorites" ~empty_label:"No favorites yet"
               ~items_sig:items ~li_class:"favorite-item"
               ~ul_class:"" ~always_bd:true ~recent;
             reactive (fun pages -> Lui_elements.column (List.map (fun page ->
               Right_sidebar_view.item_title (Sidebar_state.item_of_page page)) pages)) items]) in
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        ignore (Lui_app.start app);ignore (Lui_app.flush app);
        Runtime.read_model:=(fun () -> Lui_app.model app);
        let st = Option.get !sidebar in
        let both_icons name =
          List.length (List.filter (fun id -> Lui_store.string_prop store id "name"=Some name)
            (Lui_store.preorder store))=2 in
        List.iter (fun (name,value,expected) ->
          payload:=Wire.Array [value];
          (if recent then Sidebar_state.load_recents else Sidebar_state.load_favorites) "icon-fixture" st;
          for _=1 to 8 do Host.drain ();ignore (Lui_app.flush app) done;
          let nodes=Lui_store.preorder store in
          let glyphs=List.filter_map (fun id ->
            if Lui_store.kind store id="icon" then Lui_store.string_prop store id "name"
            else if Lui_store.ext_id store id=Some "logseq-em-emoji" then
              Option.map (fun glyph -> "emoji:"^glyph) (Lui_store.string_prop store id "text") else None) nodes in
          let target=if expected="emoji:smile" then "emoji:😄" else expected in
          let count=List.length (List.filter ((=) target) glyphs) in
          if count<>2 then Printf.eprintf "icon case %s: pages=%d glyphs=%s\n%!" name
            (List.length (Runtime.signal_get (if recent then st.recents else st.favorites))) (String.concat "," glyphs);
          expect (Printf.sprintf "%s icons must agree across both sidebars (scale %.0f, recent %b): expected %s twice"
            name scale recent expected) (count=2);
          let layout=Lui_layout.create () in
          Lui_layout.sync ~scale ~width:800. ~height:600. layout store;
          let icon_nodes=List.filter (fun id -> Lui_store.string_prop store id "name"=Some target) nodes in
          List.iter (fun id -> let rect=Option.get (Lui_layout.rect layout id) in
            expect (name^" navigation icon stays within its compact row")
              (rect.Lui_scene.w<=16.*.scale+.0.01 && rect.h<=16.*.scale+.0.01)) icon_nodes)
          cases;
        Runtime.read_model:=(fun () -> {Model.initial with repo=Some "icon-fixture";phase=Model.Ready});
        payload:=Wire.Array [entity ~icon:(icon "tabler-icon" "Star") "sync-page"];
        (if recent then Sidebar_state.load_recents else Sidebar_state.load_favorites) "icon-fixture" st;
        for _=1 to 8 do Host.drain ();ignore (Lui_app.flush app) done;
        payload:=Wire.Array [entity ~icon:(icon "tabler-icon" "Moon") "sync-page"];
        Sidebar_state.on_sync st [Subs_state.watch_key_uuid "entity" "sync-page"];
        for _=1 to 8 do Host.drain ();ignore (Lui_app.flush app) done;
        let pages=Runtime.signal_get (if recent then st.recents else st.favorites) in
        expect "Entity icon writes must refresh visible navigation summaries"
          (match pages with [page] -> Model.page_node_icon page=Some (Node_icon.tabler "Moon") && both_icons "app:moon" | _ -> false);
        let updated=Option.get (Decode.page_of_summary
          (entity ~icon:(icon "tabler-icon" "Sun") "sync-page")) in
        let model={Model.initial with repo=Some "icon-fixture";phase=Model.Ready;route_page=Some updated} in
        Sidebar_state.loaded_repo:=Some "icon-fixture";
        Sidebar_state.on_model st model;
        for _=1 to 8 do Host.drain ();ignore (Lui_app.flush app) done;
        let pages=Runtime.signal_get (if recent then st.recents else st.favorites) in
        expect "Own page writes must publish navigation icons without a remote echo"
          (match pages with [page] -> Model.page_node_icon page=Some (Node_icon.tabler "Sun") && both_icons "app:sun" | _ -> false);
        let inherited icon_name = Wire.Array [entity "inherited-sync"
          ~tags:[tag 20 "user.class/Label" ~icon:(icon "tabler-icon" icon_name)]] in
        payload:=inherited "Star";
        (if recent then Sidebar_state.load_recents else Sidebar_state.load_favorites) "icon-fixture" st;
        for _=1 to 8 do Host.drain ();ignore (Lui_app.flush app) done;
        payload:=inherited "Moon";
        Sidebar_state.on_sync st [Subs_state.watch_key_uuid "entity" "tag-20"];
        for _=1 to 8 do Host.drain ();ignore (Lui_app.flush app) done;
        let pages=Runtime.signal_get (if recent then st.recents else st.favorites) in
        expect "Tag icon writes must refresh navigation pages inheriting that icon"
          (match pages with [page] -> Model.page_node_icon page=Some (Node_icon.tabler "Moon") && both_icons "app:moon" | _ -> false)))
      [false;true]) [1.;2.]);
  List.iter prerr_endline (List.rev !failures);
  check "Native page icons through sidebar loaders" (!failures=[]);
  print_endline "native page icons through sidebar loaders: OK")


let () = with_test_entry (fun () ->
  let map fields = Wire.Map (List.map (fun (key,value) -> Wire.Keyword key,value) fields) in
  let previous_worker = !Runtime.worker in
  let tag id icon = map ["db/id",Wire.Int id;"block/title",Wire.String (string_of_int id);
    "block/uuid",Wire.Uuid (string_of_int id);"db/ident",Wire.Keyword "user.class/Label";
    "logseq.property/icon",map ["type",Wire.Keyword "tabler-icon";"id",Wire.String icon]] in
  let current = ref [tag 20 "Star";tag 10 "24Hours"] and tag_ids = ref [20;10] in
  Runtime.worker:=Some {Worker_client.invoke_fn=(fun name _ -> Js.Promise.resolve
    (match name with
    | "thread-api/get-case-page" -> map ["block/tags",Wire.Set (List.map (fun id -> Wire.Int id) !tag_ids)]
    | "thread-api/get-blocks" -> Wire.Array (List.map (fun value -> map ["block",value]) !current)
    | _ -> failwith ("Unexpected tag-icon request: "^name)));
    on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
  Fun.protect ~finally:(fun () -> Runtime.worker:=previous_worker) (fun () ->
    let page=Option.get (Decode.page_of_summary (map ["page-title",Wire.String "Tagged page"])) in
    let resolve page =
      let pending=Outliner_ops.resolve_page_tags "icon-fixture" page in
      for _=1 to 8 do Host.drain () done;
      match pending.Js.Promise.state with
      | Js.Promise.Resolved value -> value
      | Js.Promise.Rejected error -> raise error
      | Js.Promise.Pending -> failwith "Tag icon fixture did not settle" in
    let loaded=resolve page in
    let first=Model.page_node_icon loaded=Some (Node_icon.tabler "24Hours") in
    current:=[tag 20 "Star";tag 10 "Moon"];
    let refreshed=resolve loaded in
    let updated=Model.page_node_icon refreshed=Some (Node_icon.tabler "Moon") in
    current:=[];tag_ids:=[];
    let cleared=resolve refreshed in
    let removed=Model.page_node_icon cleared=None && cleared.Model.page_tags=[] in
    check "Route tag hydration and refresh must preserve ordered inherited icons"
      (first && updated && removed));
  print_endline "native route tag icon hydration and refresh: OK")


let () = with_test_entry (fun () ->
  let previous_send = !Runtime.app_send and previous_flush = !Runtime.app_flush
  and previous_model = !Runtime.read_model and previous_parent = !Platform.dom_parent_of
  and previous_editor = !Editor_state.st and previous_fields = !Editor_state.field_sigs_opt
  and previous_worker = !Runtime.worker in
  Runtime.worker:=Some {Worker_client.invoke_fn=(fun _ _ -> Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()));
    on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
  let failures=ref [] in
  let expect label condition=if not condition then failures:=label::!failures in
  let page=Option.get (Decode.page_of_summary (Wire.Map
    [Wire.kw "block/uuid",Wire.Uuid "header-click-owner";
     Wire.kw "block/title",Wire.String "Header click owner";
     Wire.kw "logseq.property/icon",Wire.Map [Wire.kw "type",Wire.Keyword "emoji";
       Wire.kw "id",Wire.String "smile"]])) in
  let model={Model.initial with repo=Some "header-click-fixture";phase=Model.Ready;
    route=Model.Page "header-click-owner";route_page=Some page} in
  let store=Lui_store.create () and edits=ref 0 in
  let registry=Lui_extension.registry () in
  Logseq_el.register_all registry;Logseq_katex.register registry;Logseq_codemirror.register registry;Logseq_editor.register registry;
  let backend={backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch;true)} in
  let app=Lui_app.create_with_extensions backend registry model
    (fun model (_ : Action.t) -> model) (fun _ ms _ ->
      Lui_elements.column [reactive (fun model -> Page.page_title_el model page) ms]) in
  Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app);
    Runtime.app_send:=previous_send;Runtime.app_flush:=previous_flush;
    Runtime.read_model:=previous_model;Platform.dom_parent_of:=previous_parent;
    Editor_state.st:=previous_editor;Editor_state.field_sigs_opt:=previous_fields;Runtime.worker:=previous_worker) (fun () ->
    ignore (Lui_app.start app);ignore (Lui_app.flush app);
    Runtime.read_model:=(fun () -> model);
    Runtime.app_send:=(fun action -> (match action with Action.Title_edit_start | Action.Title_edit_start_at _ -> incr edits | _ -> ());true);
    Runtime.app_flush:=(fun () -> ignore (Lui_app.flush app));
    Platform.dom_parent_of:=Lui_store.parent store;
    let nodes=Lui_store.preorder store in
    let glyph=List.find (fun id -> Lui_store.ext_id store id=Some "logseq-em-emoji") nodes in
    let title=List.find (fun id -> Lui_store.string_prop store id "accessibility-identifier"
      =Some "block-content-header-click-owner") nodes in
    let click id shift =
      edits:=0;Platform.last_click_ms:=neg_infinity;
      Platform.emit_event "click" (Js.Json.JObject
        ["nodeId",Js.Json.JNumber (float id);"targetId",Js.Json.JString "";
         "shiftKey",Js.Json.JBoolean shift]);
      ignore (Lui_app.flush app);!edits in
    expect "An anonymous emoji descendant of the icon button must not start title editing"
      (click glyph false=0);
    expect "Title content owns exactly one edit request"
      (click title false=1);
    expect "Shift-click title content preserves sidebar navigation ownership"
      (click title true=0);
    let hit = List.find (fun id ->
      Lui_store.string_prop store id "style-class" = Some "block-title-wrap") nodes in
    let snapshot = Native_embed.ext_snapshot (Lui_app.runtime app) hit in
    let event shift = Ui_dom_native.ev_of (Js.Json.JObject
      ["shiftKey",Js.Json.JBoolean shift; "buttons",Js.Json.JNumber 1.;
       "target",snapshot]) in
    Runtime.read_model := (fun () -> {model with route=Model.Journals; route_page=None});
    let press = event true in
    Block_selection.pointerdown press;
    expect "A journal title must not consume Shift-click as a block range"
      (not (Block_selection.consume_suppress ()));
    expect "Shift-click resolves the title's page without a route page"
      (Block_selection.shift_page_title_uuid press = page.page_uuid);
    expect "Plain title clicks stay on the main navigation path"
      (Block_selection.shift_page_title_uuid (event false) = None));
  List.iter prerr_endline (List.rev !failures);
  check "Native title content and header action click ownership" (!failures=[]);
  print_endline "native title content and header action click ownership: OK")


let node_icon_regression_failures = ref []

let () = with_test_entry (fun () ->
  let module W = Lui_window in
  let failures=ref [] in
  let expect label condition=if not condition then failures:=label::!failures in
  let map fields=Wire.Map (List.map (fun (key,value) -> Wire.Keyword key,value) fields) in
  let icon ?color kind id=map (["type",Wire.Keyword kind;"id",Wire.String id]
    @ match color with None -> [] | Some value -> ["color",Wire.String value]) in
  let tag ?icon:own id ident=map (["db/id",Wire.Int id;"db/ident",Wire.Keyword ident;
    "block/title",Wire.String ident;"block/uuid",Wire.Uuid ("tag-"^string_of_int id)]
    @ match own with None -> [] | Some value -> ["logseq.property/icon",value]) in
  let page_tag=tag 1 "logseq.class/Page" in
  let entity ?(tags=[]) ?icon:own ?asset ()=map
    (["db/id",Wire.Int 70;"block/uuid",Wire.Uuid "search-icon-owner";
      "block/title",Wire.String "Task 汉字 café 👋";"block/name",Wire.String "task";
      "page?",Wire.Bool true;"block/tags",Wire.List (page_tag::tags)]
     @ (match own with None -> [] | Some value -> ["logseq.property/icon",value])
     @ (match asset with None -> [] | Some value -> ["logseq.property.asset/type",Wire.String value])) in
  let cases=
    ["page",entity (),["app:file"],["app:file"],["app:file"],[],None;
     "class",entity ~tags:[tag 2 "logseq.class/Tag"] (),["app:hash"],["app:hash"],["app:hash"],[],None;
     "property",entity ~tags:[tag 2 "logseq.class/Property"] (),["app:letter-p"],["app:letter-p"],["app:letter-p"],[],None;
     "explicit Tabler",entity ~icon:(icon "tabler-icon" "24Hours") (),
       ["app:file";"app:hours-24"],["app:hours-24"],["app:hours-24"],["app:hours-24"],None;
     "explicit color",entity ~icon:(icon ~color:"#13579b" "tabler-icon" "Star") (),
       ["app:file";"app:star"],["app:star"],["app:star"],["app:star"],Some "#13579b";
     "emoji class",entity ~tags:[tag 2 "logseq.class/Tag"] ~icon:(icon "emoji" "smile") (),
       ["app:hash";"emoji:😄"],["emoji:😄"],["emoji:😄"],["emoji:😄"],None;
     "inherited order",entity ~tags:[tag 20 "user.class/Later" ~icon:(icon "tabler-icon" "Star");
       tag 10 "user.class/First" ~icon:(icon "tabler-icon" "24Hours")] (),
       ["app:hours-24"],["app:hours-24"],["app:hours-24"],["app:hours-24"],None;
     "inherited color",entity ~tags:[tag 10 "user.class/First" ~icon:(icon ~color:"#13579b" "tabler-icon" "Star")] (),
       ["app:star"],["app:star"],["app:star"],["app:star"],Some "#13579b";
     "class before inherited",entity ~tags:[tag 2 "logseq.class/Tag" ~icon:(icon "tabler-icon" "Star")] (),
       ["app:hash"],["app:hash"],["app:hash"],["app:hash"],None;
     "property before inherited",entity ~tags:[tag 2 "logseq.class/Property" ~icon:(icon "emoji" "smile")] (),
       ["app:letter-p"],["app:letter-p"],["app:letter-p"],["app:letter-p"],None;
     "class before PDF",entity ~tags:[tag 2 "logseq.class/Tag"] ~asset:"pdf" (),
       ["app:hash"],["app:hash"],["app:hash"],["app:hash"],None] in
  let previous_services= !Cmdk_state.services_ref in
  Fun.protect ~finally:(fun () -> Cmdk_state.services_ref:=previous_services) (fun () ->
    List.iter (fun scale ->
      let payload=ref (entity ()) and opened=ref [] in
      let services={ (Cmdk_host.services ()) with
        repo=(fun () -> Some "search-icon-fixture");route_is_page=(fun () -> false);
        commands=(fun () -> []);plugin_commands=(fun () -> []);
        sidebar_recent_ids=(fun _ -> [70]);sidebar_open_uuid=(fun uuid -> opened:=uuid::!opened);
        console_error=(fun label error -> raise (Failure (label^": "^Printexc.to_string error)));
        invoke=(fun name _ -> match name with
          | "thread-api/search-blocks" -> Ui_task.resolve (map
              ["items",Wire.Array [!payload];"matched-count",Wire.Int 1])
          | "thread-api/get-recent-pages" -> Ui_task.resolve (Wire.Array [!payload])
          | _ -> failwith ("Unexpected search icon request: "^name)) } in
      Cmdk_state.services_ref:=Some services;
      let store=Lui_store.create () and state=ref None in
      let backend={backend_profile=profile MacOS GenericHost;
        apply_batch=(fun batch -> Lui_store.apply_batch store batch;true)} in
      let registry=Lui_extension.registry () in
      Logseq_el.register_all registry;Logseq_katex.register registry;Logseq_codemirror.register registry;Logseq_editor.register registry;
      let app=Lui_app.create_with_extensions backend registry () (fun () () -> ())
        (fun ctx _ _ ->
          let st=Cmdk_state.make ~register:false ctx.Lui_ui.ui_scheduler services in
          let first=Cmdk_state.item_of_row !payload 0
          and recent=Option.get (Cmdk_state.recents_item_of_wire !payload)
          and block=Decode.block_of_wire !payload in
          let node=Signal.state ctx.Lui_ui.ui_scheduler first
          and recent=Signal.state ctx.Lui_ui.ui_scheduler recent
          and block=Signal.state ctx.Lui_ui.ui_scheduler block in
          state:=Some (st,node,recent,block);
          let tree library block=
            match Tree.node_icon ~library block with
            | Some value -> Tree.icon_el "search-icon-tree" value
            | None -> Lui_elements.box [] in
          Lui_elements.column ~width:520
            [Lui_elements.column ~height:96 ~accessibility_identifier:"search-icon-result"
               [Cmdk_view.item_row services st (Signal.value node)];
             Lui_elements.column ~height:96 ~accessibility_identifier:"search-icon-recent"
               [Cmdk_view.item_row services st (Signal.value recent)];
             Lui_elements.column ~height:24 ~accessibility_identifier:"search-icon-tree"
               [reactive (tree false) (Signal.value block)];
             Lui_elements.column ~height:24 ~accessibility_identifier:"search-icon-library"
               [reactive (tree true) (Signal.value block)]]) in
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        ignore (Lui_app.start app);ignore (Lui_app.flush app);
        let st,node,recent,block=Option.get !state in
        let settle ()=for _=1 to 8 do Host.drain ();ignore (Lui_app.flush app) done in
        let root name=List.find (fun id -> Lui_store.string_prop store id "accessibility-identifier"=Some name)
          (Lui_store.preorder store) in
        let rec subtree id=id::List.concat_map (fun node -> subtree (Lui_store.node_id node)) (Lui_store.children store id) in
        let glyphs name=List.filter_map (fun id ->
          if Lui_store.kind store id="icon" then
            Option.map (fun name -> id,name) (Lui_store.string_prop store id "name")
          else if Lui_store.ext_id store id=Some "logseq-em-emoji"
               || Lui_store.string_prop store id "style-class"=Some "ui__icon" then
            Option.map (fun text -> id,"emoji:"^text) (Lui_store.string_prop store id "text")
          else None) (subtree (root name)) in
        List.iter (fun (label,wire,search_icons,recent_icons,tree_icons,library_icons,color) ->
          payload:=wire;
          Cmdk_state.set st {(Cmdk_state.get st) with open_=true};
          let loaded=ref None in
          ignore (Ui_task.bind (Cmdk_state.run_search services "search-icon-fixture" "Task" false 10)
            (fun (items,total) -> loaded:=Some (items,total);Ui_task.resolve ()));
          Cmdk_state.load_recents st "search-icon-fixture";settle ();
          let items,total=Option.get !loaded in
          expect (label^" search count") (total=1 && List.length items=1);
          let item={(List.hd items) with Cmdk_state.idx=0}
          and recent_item=List.hd (Cmdk_state.get st).Cmdk_state.recents in
          Signal.set node item;Signal.set recent recent_item;
          Signal.set block (Decode.block_of_wire wire);ignore (Lui_app.flush app);
          List.iter (fun (owner,expected) ->
            let actual=List.map snd (glyphs owner) in
            expect (Printf.sprintf "%s scale %.0f %s expected %s, received %s"
              label scale owner (String.concat "," expected) (String.concat "," actual)) (actual=expected);
            Option.iter (fun color -> List.iter (fun (id,name) ->
              if name="app:star" then expect (label^" explicit foreground color")
                (Lui_store.string_prop store id "foreground"=Some color)) (glyphs owner)) color)
            ["search-icon-result",search_icons;"search-icon-recent",recent_icons;
             "search-icon-tree",tree_icons;"search-icon-library",library_icons];
          let retained=glyphs "search-icon-result" in
          List.iter (fun query ->
            Signal.set node {item with Cmdk_state.iq=query;ihl=true;imouse=true};ignore (Lui_app.flush app);
            expect (label^" glyph identity survives query/highlight-only changes")
              (glyphs "search-icon-result"=retained)) ["Ta";"Task";"汉字";""];
          let layout=Lui_layout.create () in
          let scene=Lui_scene.create
            ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:1 ~h:1)
            ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:1 ~h:1) in
          let engine=Text_engine.create ~scene:(fun () -> scene) ~scale:(fun () -> scale)
            ~store:(fun () -> store) in
          Lui_layout.sync ~scale ~text_flow:(Text_engine.text_flow engine) ~width:(520.*.scale) ~height:(720.*.scale)
            ~measure:(fun id text width _ -> Some (Text_engine.pad_size store id ~scale
              (Text_engine.measure_text ~width:(Host_interaction.measure_width width) engine id text)))
            layout store;
          let rects=W.Rects.create () in
          List.iter (fun id -> Option.iter (Hashtbl.replace rects id) (Lui_layout.rect layout id))
            (Lui_store.preorder store);
          let row=List.find (fun id -> Lui_store.bool_prop store id "press-enabled")
            (subtree (root "search-icon-result")) in
          let result_nodes=subtree (root "search-icon-result") in
          let main=List.find (fun id -> Lui_store.string_prop store id "style-class"=
            Some "cp__cmdk-item-main-text") result_nodes in
          let title=List.find (fun id -> match Lui_store.string_prop store id "text" with
            | Some value -> String.starts_with ~prefix:"Task" value
            | None -> false) result_nodes in
          if item.Cmdk_state.inline_icon=None then
            expect (label^" absent inline icon adds no title gap")
              (abs_float ((W.Rects.get rects title).Lui_scene.x-.(W.Rects.get rects main).x)<0.01);
          List.iter (fun (id,_) ->
            let ui=W.Ui.create () in W.Ui.set_scale ui scale;
            let r=W.Rects.get rects id in let x,y=(r.Lui_scene.x+.r.w/.2.)/.scale,(r.y+.r.h/.2.)/.scale in
            ignore (W.Ui.handle ui store rects (W.Input.Move (x,y)));
            ignore (W.Ui.handle ui store rects (W.Input.Button_down (x,y,W.Input.Left,1,W.Input.mods_none)));
            let actions=W.Ui.handle ui store rects (W.Input.Button_up (x,y,W.Input.Left,W.Input.mods_none)) in
            let targets=List.filter_map (function W.Dispatch (Press id) -> Some id | _ -> None) actions in
            if label="page" && targets<>[row] then Printf.eprintf
              "search glyph click scale=%.0f glyph=%d row=%d rect=%.1f,%.1f %.1fx%.1f targets=%s actions=%s\n%!"
              scale id row r.Lui_scene.x r.y r.w r.h (String.concat "," (List.map string_of_int targets))
              (String.concat "," (List.map (function
                | W.Dispatch event -> string_of_int (Lui_protocol.event_node event)
                | _ -> "other") actions));
            expect (label^" glyph click has exactly one result action owner") (targets=[row])) retained;
          let group : Cmdk_state.group={gid=G_nodes;gtitle="Results";gitems=[item];gtotal=1;
            glimit=10;gexpanded=false;gfilter_active=false} in
          Cmdk_state.set st {Cmdk_state.initial_view with open_=true;hl=0;groups=[group]};
          opened:=[];Cmdk_state.run_highlighted_sidebar st;
          expect (label^" keyboard sidebar action retains entity identity") (!opened=["search-icon-owner"])) cases))
      [1.;2.]);
  node_icon_regression_failures := List.rev_append !failures !node_icon_regression_failures;
  if !failures=[] then print_endline "native structured search, recent and block icons: OK")


let () = with_test_entry (fun () ->
  let map fields=Wire.Map (List.map (fun (key,value) -> Wire.Keyword key,value) fields) in
  let previous_worker= !Runtime.worker and previous_model= !Runtime.read_model in
  let own kind id=map ["type",Wire.Keyword kind;"id",Wire.String id] in
  let tag id value=map (["db/id",Wire.Int id;"block/title",Wire.String (string_of_int id);
    "block/uuid",Wire.Uuid ("tag-"^string_of_int id);"db/ident",Wire.Keyword "user.class/Label"]
    @ match value with None -> [] | Some value -> ["logseq.property/icon",value]) in
  let metadata=ref [tag 20 (Some (own "tabler-icon" "Star"));tag 10 (Some (own "tabler-icon" "24Hours"))] in
  Runtime.read_model:=(fun () -> {Model.initial with repo=Some "block-icon-fixture"});
  Runtime.worker:=Some {Worker_client.invoke_fn=(fun name _ ->
    if name<>"thread-api/get-blocks" then failwith ("Unexpected block icon request: "^name);
    Js.Promise.resolve (Wire.Array (List.map (fun entity -> map ["block",entity]) !metadata)));
    on_message=(fun _ _ -> ());dead=Js.Promise.make (fun ~resolve:_ ~reject:_ -> ())};
  Fun.protect ~finally:(fun () -> Runtime.worker:=previous_worker;Runtime.read_model:=previous_model) (fun () ->
    let bare=Decode.block_of_wire (map ["block/uuid",Wire.Uuid "block-icon-owner";
      "block/title",Wire.String "Tagged block";"block/tags",Wire.Set [Wire.Int 20;Wire.Int 10]]) in
    let resolve block=
      let promise=Outliner_ops.resolve_block_tags [block] in
      for _=1 to 8 do Host.drain () done;
      match promise.Js.Promise.state with
      | Js.Promise.Resolved [block] -> block
      | Js.Promise.Rejected error -> raise error
      | _ -> failwith "Block icon hydration fixture did not settle" in
    let loaded=resolve bare in
    let first=match Tree.node_icon ~library:false loaded with
      | Some icon -> icon.Model.icon_kind="tabler-icon" && icon.icon_id="24Hours"
      | None -> false in
    metadata:=[tag 20 (Some (own "tabler-icon" "Star"));tag 10 (Some (own "emoji" "smile"))];
    let updated=resolve loaded in
    let changed=match Tree.node_icon ~library:false updated with
      | Some icon -> icon.Model.icon_kind="emoji" && icon.icon_id="smile"
      | None -> false in
    metadata:=[tag 20 None;tag 10 None];
    let cleared=resolve updated in
    if not (first && changed && Tree.node_icon ~library:false cleared=None) then
      node_icon_regression_failures := "Block tag hydration must order, update and remove inherited icons"::!node_icon_regression_failures);
  ())

let () =
  List.iter prerr_endline (List.rev !node_icon_regression_failures);
  check "Native structured node icon regressions" (!node_icon_regression_failures=[]);
  print_endline "native block tag icon hydration and refresh: OK"


let () = with_test_entry (fun () ->
  let module W = Lui_window in
  let failures = ref [] in
  let services = Cmdk_host.services () in
  let initial : Cmdk_state.item =
    { ikey="breadcrumb-fixture";idx=0;gid=G_nodes;ititle="Result 汉字 café";
      info=None;header=Some "Parent";iicon=Some (Node_icon.tabler "point-filled");
      inline_icon=None;isc="";ibadge=No_badge;act=Open_block "breadcrumb-owner";
      ihl=false;imouse=false;iq="" } in
  List.iter (fun scale -> List.iter (fun width ->
    let store = Lui_store.create () in
    let backend = { backend_profile=profile MacOS GenericHost;
      apply_batch=(fun batch -> Lui_store.apply_batch store batch;true) } in
    let section name child = Lui_elements.column ~accessibility_identifier:name [child] in
    let app = Lui_app.create backend initial (fun _ next -> next)
      (fun ctx source _ ->
        let state = Cmdk_state.make ~register:false ctx.Lui_ui.ui_scheduler services in
        Lui_elements.column ~width ~cross:`stretch
          [section "breadcrumb-result" (Cmdk_view.item_row services state source);
           section "breadcrumb-group-title"
             (Ui_components.cmdk_group_title ~key:"title" ~value:"Nodes" ~on_press:(fun _ -> ()));
           section "breadcrumb-group-count" (Ui_components.cmdk_group_count ~key:"count" ~value:"7");
           section "breadcrumb-search-only" (Ui_components.cmdk_search_only_name ~key:"filter" ~value:"Page filter")]) in
    Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
      ignore (Lui_app.start app);ignore (Lui_app.flush app);
      let scene = Lui_scene.create
        ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:1 ~h:1)
        ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:1 ~h:1) in
      let engine = Text_engine.create ~scene:(fun () -> scene) ~scale:(fun () -> scale)
        ~store:(fun () -> store) in
      let layout = Lui_layout.create () in
      let sync () = Lui_layout.sync ~scale ~text_flow:(Text_engine.text_flow engine) ~width:(float width *. scale) ~height:(720. *. scale)
        ~measure:(fun id text offered _ -> Some (Text_engine.pad_size store id ~scale
          (Text_engine.measure_text ~width:(Host_interaction.measure_width offered) engine id text)))
        layout store in
      let root name = List.find (fun id -> Lui_store.string_prop store id "accessibility-identifier"=Some name)
        (Lui_store.preorder store) in
      let rec subtree id = id::List.concat_map subtree (Lui_store.child_ids store id) in
      let rect id = Option.get (Lui_layout.rect layout id) in
      let expect label condition = if not condition then failures :=
        (Printf.sprintf "%s width=%d scale=%.0f" label width scale)::!failures in
      let close a b = abs_float (a-.b)<0.01 in
      let paths = ["Parent";"Parent 汉字 café 👋 / Nested";
        String.concat " / " (List.init 20 (fun _ -> "Parent 汉字 café 👋"))] in
      List.iter (fun path -> List.iter (fun badge -> List.iter (fun query ->
        ignore (Lui_app.send app {initial with Cmdk_state.header=Some path;ibadge=badge;iq=query});
        ignore (Lui_app.flush app);sync ();
        let ids = subtree (root "breadcrumb-result") in
        let find_class name = List.find (fun id -> Lui_store.string_prop store id "style-class"=Some name) ids in
        let header = find_class "breadcrumb" and main = find_class "cp__cmdk-item-main-text" in
        let header_label = List.find (fun id ->
          Lui_store.kind store id="text" && Lui_store.string_prop store id "text"=Some path)
            (Lui_store.child_ids store header) and title_label =
          List.find (fun id -> Lui_store.kind store id="text") (Lui_store.child_ids store main) in
        let h = rect header and title = rect title_label and label = rect header_label in
        let row = List.find (fun id -> Lui_store.bool_prop store id "press-enabled") ids in
        if badge=Cmdk_state.Header_badge then begin
          let badge_node = List.find (fun id -> id<>header_label && Lui_store.kind store id="text") (Lui_store.child_ids store header) in
          let text = Option.get (Lui_store.string_prop store badge_node "text") in
          let natural_width,_ = Text_engine.pad_size store badge_node ~scale
            (Text_engine.measure_text ~width:0. engine badge_node text) in
          expect (Printf.sprintf "Breadcrumb badge retains its readable intrinsic width (path=%d actual=%.1f expected=%.1f)"
            (String.length path) ((rect badge_node).w/.scale) (natural_width/.scale))
            ((rect badge_node).w+.0.01>=natural_width)
        end;
        expect "Breadcrumb has the reference 32-point inset" (close (label.x-.h.x) (32.*.scale));
        expect "Breadcrumb and result title start at the same position" (close label.x title.x);
        expect "Breadcrumb preserves a two-point gap before result content"
          (close ((rect main).y-.(h.y+.h.h)) (2.*.scale));
        (* Compact Current Page badge stays on the 16px crumb line, so
           header-badge rows match the 46px no-badge height (was 48). *)
        expect (Printf.sprintf "Result height includes the negative breadcrumb margin (path=%d badge=%b query=%S row=%.1f header=%.1f title=%.1f)"
          (String.length path) (badge=Cmdk_state.Header_badge) query ((rect row).h/.scale) (h.h/.scale) (title.h/.scale))
          (close (rect row).h (46.*.scale));
        let rects = W.Rects.create () in
        List.iter (fun id -> Option.iter (Hashtbl.replace rects id) (Lui_layout.rect layout id)) (Lui_store.preorder store);
        let ui = W.Ui.create () in W.Ui.set_scale ui scale;
        let x = (label.x+.min (8.*.scale) (label.w/.2.))/.scale
        and y = (label.y+.label.h/.2.)/.scale in
        ignore (W.Ui.handle ui store rects (W.Input.Move (x,y)));
        ignore (W.Ui.handle ui store rects (W.Input.Button_down (x,y,W.Input.Left,1,W.Input.mods_none)));
        let actions = W.Ui.handle ui store rects (W.Input.Button_up (x,y,W.Input.Left,W.Input.mods_none)) in
        let owners = List.filter_map (function W.Dispatch (Press id) -> Some id | _ -> None) actions in
        expect "Breadcrumb pointer activation has one result owner" (owners=[row])) ["";"Parent"])
        [Cmdk_state.No_badge;Cmdk_state.Header_badge]) paths;
      List.iter (fun (name,label,inset) ->
        let container = List.hd (Lui_store.child_ids store (root name)) in
        let text = List.find (fun id -> Lui_store.string_prop store id "text"=Some label) (subtree container) in
        expect (name^" keeps its fixed inset in a stretched row")
          (close ((rect text).x-.(rect container).x) (inset*.scale)))
        ["breadcrumb-group-title","Nodes",2.;"breadcrumb-group-count","7",6.;
         "breadcrumb-search-only","Page filter",4.])) [360;520;900]) [1.;2.];
  List.iter prerr_endline (List.rev !failures);
  check "Native search breadcrumb and fixed inset parity" (!failures=[]);
  print_endline "native search breadcrumb and fixed inset parity: OK")


let () = with_test_entry (fun () ->
  let failures = ref [] in
  let services = Cmdk_host.services () in
  let long = "A very long table title 汉字 café with many words to test single line clipping across the whole cell #Task" in
  let initial : Cmdk_state.item =
    {ikey="flow-fixture";idx=0;gid=G_nodes;ititle="Short title";info=None;header=None;
     iicon=Some (Node_icon.tabler "point-filled");inline_icon=None;isc="";
     ibadge=No_badge;act=Open_block "flow-owner";ihl=false;imouse=false;iq=""} in
  List.iter (fun scale ->
    let store=Lui_store.create () in
    let backend={backend_profile=profile MacOS GenericHost;
      apply_batch=(fun batch -> Lui_store.apply_batch store batch;true)} in
    let registry=Lui_extension.registry () in
    Logseq_el.register_all registry;Logseq_katex.register registry;Logseq_codemirror.register registry;Logseq_editor.register registry;
    let app=Lui_app.create_with_extensions backend registry initial (fun _ next -> next)
      (fun ctx source _ ->
        let state=Cmdk_state.make ~register:false ctx.Lui_ui.ui_scheduler services in
        Cmdk_view.item_row services state source) in
    Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
      ignore (Lui_app.start app);ignore (Lui_app.flush app);
      let scene=Lui_scene.create ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:1 ~h:1)
        ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:1 ~h:1) in
      let engine=Text_engine.create ~scene:(fun () -> scene) ~scale:(fun () -> scale) ~store:(fun () -> store) in
      let layout=Lui_layout.create () in
      let main ()=List.find (fun id -> Lui_store.string_prop store id "style-class"=Some "cp__cmdk-item-main-text")
        (Lui_store.preorder store) in
      let owner ()=List.find (fun id -> Lui_store.bool_prop store id "press-enabled") (Lui_store.preorder store) in
      let original_owner=owner () in
      List.iter (fun (inline_icon,ibadge,info) -> List.iter (fun width -> List.iter (fun (title,query,lines) ->
        ignore (Lui_app.send app {initial with Cmdk_state.ititle=title;iq=query;inline_icon;ibadge;info});ignore (Lui_app.flush app);
        Lui_layout.sync ~scale ~width:(width*.scale) ~height:(720.*.scale)
          ~text_flow:(Text_engine.text_flow engine)
          ~measure:(fun id text offered _ -> Some (Text_engine.pad_size store id ~scale
            (Text_engine.measure_text ~width:(Host_interaction.measure_width offered) engine id text))) layout store;
        let r=Option.get (Lui_layout.rect layout (main ())) in
        if abs_float (r.h-.float lines*.20.*.scale)>0.02 then failures:=
          Printf.sprintf "Search flow width=%.0f scale=%.0f query=%S expected=%d actual=%.1f"
            width scale query lines (r.h/.scale)::!failures;
        (match Text_engine.flow_surface engine (main ()) r with
         | None -> failures:="Search results must use a shared inline paragraph"::!failures
         | Some surface ->
           if Array.length surface.Text_engine.surface_layout.Host_platform.Text.lay_lines<>lines then
             failures:="Search shaping and measured line counts disagree"::!failures;
           if title=long && width=360. && not (String.ends_with ~suffix:"…" surface.surface_layout.lay_text) then
             failures:="Long search results must paint their trailing ellipsis"::!failures);
        let placed id=Option.get (Lui_layout.rect layout id) in
        let painted_icons=ref [] in
        let image id region =
          let result=Host_icons.image_of ~hooks:icon_hooks store scale id region in
          if result<>None then painted_icons:=id::!painted_icons;
          result in
        let hooks={icon_hooks with Lui_paint.layout=Lui_layout.layout_hook layout;
          text_flow=Text_engine.text_flow engine;text_flow_ops=Text_engine.text_flow_ops engine;
          text_ops=Text_engine.text_ops engine;image_of=(fun id -> image id (placed id));image_in=image} in
        Lui_paint.paint hooks store scene ~width:(int_of_float (width*.scale)) ~height:(int_of_float (720.*.scale))
          ~scale ~clear:(Lui_scene.color 255 255 255 255);
        if scene.Lui_scene.glyphs=[] then failures:="Search paragraph lost its painted glyphs"::!failures;
        (match inline_icon with
         | Some value when value.Node_icon.icon_kind="tabler-icon" ->
           if List.length (List.sort_uniq Int.compare !painted_icons)<2 then
             failures:="Search paragraph must paint its inline icon as well as the leading chip"::!failures
         | _ -> ());
        if owner ()<>original_owner then failures:="Search result owner remounted during text update"::!failures)
        ["Short title","",1;"Short\n \t title","",1;long,"",2;long,"very long",2;"Short title","title",1]) [360.;520.])
        [None,Cmdk_state.No_badge,None;
         Some (Node_icon.tabler "Star"),Cmdk_state.Text_badge,Some "Related";
         Some {Node_icon.icon_kind="emoji";icon_id="smile";icon_color=None},Cmdk_state.No_badge,None])) [1.;2.];
  List.iter prerr_endline (List.rev !failures);
  check "Native two-line search result flow" (!failures=[]);
  print_endline "native two-line search result flow: OK")


let () = with_test_entry (fun () ->
  let previous_width=Host.inner_width () and previous_height=Host.inner_height () in
  let failures=ref [] in
  Fun.protect ~finally:(fun () -> Host.set_window_size previous_width previous_height) (fun () ->
    List.iter (fun scale -> List.iter (fun (width,expected) ->
      Host.set_window_size width 720.;
      let store=Lui_store.create () in
      let backend={backend_profile=profile MacOS GenericHost;
        apply_batch=(fun batch -> Lui_store.apply_batch store batch;true)} in
      let services=Cmdk_host.services () in
      let registry=Lui_extension.registry () in
      Logseq_el.register_all registry;Logseq_katex.register registry;Logseq_codemirror.register registry;Logseq_editor.register registry;
      let app=Lui_app.create_with_extensions backend registry () (fun () () -> ())
        (fun context _ _ -> Cmdk_view.modal_shell services
          (Cmdk_state.make ~register:false context.Lui_ui.ui_scheduler services)) in
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        ignore (Lui_app.start app);ignore (Lui_app.flush app);
        let dialog=List.find (fun id -> Lui_store.kind store id="dialog") (Lui_store.preorder store) in
        let layout=Lui_layout.create () in
        Lui_layout.sync ~scale ~width:(width*.scale) ~height:(720.*.scale)
          ~measure:(fun _ text _ _ -> Some (float (String.length text)*.7.*.scale,20.*.scale)) layout store;
        let actual=(Option.get (Lui_layout.rect layout dialog)).w/.scale in
        if abs_float (actual-.expected)>0.01 then failures:=
          Printf.sprintf "Search modal width=%.0f scale=%.0f expected=%.0f actual=%.1f" width scale expected actual::!failures))
      [360.,326.;600.,542.;1280.,898.]) [1.;2.]);
  List.iter prerr_endline (List.rev !failures);
  check "Native responsive search panel border-box width" (!failures=[]);
  print_endline "native responsive search panel border-box width: OK")

let () = with_test_entry (fun () ->
  let module W = Lui_window in
  let previous_width=Host.inner_width () and previous_height=Host.inner_height ()
  and previous_flush= !Runtime.app_flush in
  let failures=ref [] in
  let expect message condition=if not condition then failures:=message::!failures in
  Fun.protect ~finally:(fun () ->
    Host.set_window_size previous_width previous_height;Runtime.app_flush:=previous_flush) (fun () ->
    List.iter (fun scale -> List.iter (fun action ->
      Host.set_window_size 1280. 720.;
      let listeners ()=List.length
        (Option.value (Hashtbl.find_opt Platform.window_listeners "resize") ~default:[]) in
      let before=listeners () in
      let store=Lui_store.create () in
      let backend={backend_profile=profile MacOS GenericHost;
        apply_batch=(fun batch -> Lui_store.apply_batch store batch;true)} in
      let services=Cmdk_host.services () in
      let registry=Lui_extension.registry () in
      Logseq_el.register_all registry;Logseq_katex.register registry;Logseq_codemirror.register registry;Logseq_editor.register registry;
      let selected : Cmdk_state.item =
        {ikey="responsive-hint";idx=0;gid=G_nodes;ititle="Matched title";info=None;header=None;
         iicon=None;inline_icon=None;isc="";ibadge=No_badge;act=action;
         ihl=true;imouse=false;iq=""} in
      let app=Lui_app.create_with_extensions backend registry () (fun () () -> ())
        (fun context _ _ ->
          let state=Cmdk_state.make ~register:false context.Lui_ui.ui_scheduler services in
          let group : Cmdk_state.group =
            {gid=G_nodes;gtitle="Nodes";gitems=[selected];gtotal=1;glimit=10;
             gexpanded=false;gfilter_active=false} in
          Signal.set state.Cmdk_state.vs
            {Cmdk_state.initial_view with open_=true;groups=[group];hl=0;tip=1};
          Lui_elements.column [Cmdk_view.hints services state]) in
      Runtime.app_flush:=(fun () -> ignore (Lui_app.flush app));
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        ignore (Lui_app.start app);ignore (Lui_app.flush app);
        let buttons ()=List.filter (fun id -> Lui_store.kind store id="button") (Lui_store.preorder store) in
        let original_buttons=buttons () in
        let actions=Option.get (Lui_store.parent store (List.hd original_buttons)) in
        let layout=Lui_layout.create () in
        let scene=Lui_scene.create ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:1 ~h:1)
          ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:1 ~h:1) in
        let engine=Text_engine.create ~scene:(fun () -> scene) ~scale:(fun () -> scale) ~store:(fun () -> store) in
        let footer=List.find (fun id -> Lui_store.string_prop store id "style-class"=Some "hints")
          (Lui_store.preorder store) in
        List.iter (fun width ->
          Host.set_window_size width 720.;Platform.emit_event "resize" (Js.Json.JObject []);
          ignore (Lui_app.flush app);
          let available=min 898. (width*.0.9+.2.)-.2. in
          Lui_layout.sync ~scale ~width:(available*.scale) ~height:(720.*.scale)
            ~text_flow:(Text_engine.text_flow engine)
            ~measure:(fun id text width _ -> Some (Text_engine.pad_size store id ~scale
              (Text_engine.measure_text ~width:(Host_interaction.measure_width width) engine id text))) layout store;
          let rects=W.Rects.create () in
          List.iter (fun id -> Option.iter (Hashtbl.replace rects id) (Lui_layout.rect layout id))
            (Lui_store.preorder store);
          let rect=Option.value (Lui_layout.rect layout actions) ~default:{Lui_scene.x=0.;y=0.;w=0.;h=0.} in
          expect (Printf.sprintf "Search actions visibility at %.0f/%.0f does not match the reference breakpoint" width scale)
            ((rect.w>0. && rect.h>0.)=(width>=768.));
          expect "Resizing search hints must retain action button identities" (buttons ()=original_buttons);
          let height=(Option.get (Lui_layout.rect layout footer)).h/.scale in
          (match width with
           | 600. | 767. -> expect (Printf.sprintf "Hidden-action footer at %.0f/%.0f is %.1f instead of 41 points" width scale height)
               (abs_float (height-.41.)<0.1)
           | 1280. -> expect (Printf.sprintf "Wide footer at scale %.0f is %.1f instead of 45 points" scale height)
               (abs_float (height-.45.)<0.1)
           | _ -> ());
          List.iter (fun button ->
            let padding=Lui_paint.text_placement_of store button in
            expect "Search action buttons must retain the reference twelve-point horizontal inset"
              (padding.tp_pad_left=12. && padding.tp_pad_right=12.);
            expect "Search action button text must use the reference row type scale"
              (Lui_store.string_prop store button "font-size"=Some "var(--lx-text-row)")) original_buttons;
          if width<768. then begin
            let hit=W.hit_path store rects ~x:(available*.scale-.4.) ~y:12. in
            expect "Hidden search actions remain pointer targets"
              (not (List.exists (fun id -> List.mem id original_buttons) hit))
          end)
          [1280.;360.;600.;767.;768.;800.;360.;1280.]);
      expect "Search hint disposal leaks a viewport subscription" (listeners ()=before))
      [Cmdk_state.Open_page "page";Cmdk_state.Open_block "block";Cmdk_state.Open_file "logseq/config.edn";
       Cmdk_state.Create_page "New";Cmdk_state.Set_filter G_nodes;Cmdk_state.Run "go/home"]) [1.;2.]);
  List.iter prerr_endline (List.rev !failures);
  check "Native responsive search hint visibility and ownership" (!failures=[]);
  print_endline "native responsive search hint visibility and ownership: OK")

let () = with_test_entry (fun () ->
  let module A=Lui_window.Assembly in
  let module W=Lui_window in
  let old_read= !Runtime.read_model and old_send= !Runtime.app_send and old_flush= !Runtime.app_flush
  and old_sidebar= !Sidebar_state.st_ref and old_signal= !Sidebar_state.model_signal
  and old_width=Host.inner_width () and old_height=Host.inner_height () in
  let keys=["ls-left-sidebar-width-px";"ls-left-sidebar-width";"ls-right-sidebar-width"] in
  let storage=List.map (fun key -> key,Ui_services.storage_get key) keys in
  let listeners=Hashtbl.copy Platform.window_listeners and captures=Hashtbl.copy Platform.capture_listeners
  and old_performance=(Option.get (Ui_services.native_performance ())).current () in
  let failures=ref [] in
  let expect message condition=if not condition then failures:=message::!failures in
  let saved_performance=(Option.get (Ui_services.native_performance ())).current () in
  Fun.protect ~finally:(fun () ->
    Platform.update_native_performance saved_performance;
    Runtime.read_model:=old_read;Runtime.app_send:=old_send;Runtime.app_flush:=old_flush;
    Sidebar_state.st_ref:=old_sidebar;Sidebar_state.model_signal:=old_signal;
    Host.set_window_size old_width old_height;
    Hashtbl.clear Platform.window_listeners;Hashtbl.iter (Hashtbl.replace Platform.window_listeners) listeners;
    Hashtbl.clear Platform.capture_listeners;Hashtbl.iter (Hashtbl.replace Platform.capture_listeners) captures;
    Platform.update_native_performance old_performance;
    List.iter (fun (key,value) -> match value with Some value -> Ui_services.storage_set key value
      | None -> Ui_services.storage_remove key) storage) (fun () ->
    (* The harness drives no render loop, so the presentation sample would
       stay Unavailable and the diagnostics strip would hide itself. Publish
       the idle sample a Metal host rests in: this suite profiles macOS, and
       the shell geometry contract under test is the visible status row. *)
    Platform.update_native_performance {Ui_services.fps=Ui_services.Idle;panel_open=false};
    List.iter (fun scale -> List.iter (fun route ->
      List.iter Ui_services.storage_remove keys;
      reset_view_state ();
      Sidebar_state.st_ref:=None;Sidebar_state.model_signal:=None;
      Hashtbl.clear Platform.window_listeners;Hashtbl.clear Platform.capture_listeners;
      Host.set_window_size 1280. 720.;
      let subscriptions=Hashtbl.length Platform.native_performance_listeners in
      let engine=ref None in
      let surface=A.create ~layout:(module Lui_layout) ~scale_cell:(ref scale)
        ~text:{measure=(fun id value -> Text_engine.measure_text (Option.get !engine) id value);
          text_ops=(fun _ _ _ _ -> []);hit_text=(fun _ _ ~lx:_ ~ly:_ ~lw:_ ~lh:_ -> 0);
          caret_ops=(fun _ _ ~lw:_ ~lh:_ ->
            {W.Ui.c_before=Fun.id;c_after=Fun.id;c_up=Fun.id;c_down=Fun.id;
             c_rect=(fun _ -> 0.,0.,20.*.scale)})}
        ~renderer:{Lui_host.name="narrow-shell-test";render=(fun _ -> Bytes.empty)}
        ~width:(int_of_float (1280.*.scale)) ~height:(int_of_float (720.*.scale)) () in
      let store=A.store surface in
      let scene=Lui_scene.create ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:1 ~h:1)
        ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:1 ~h:1) in
      engine:=Some (Text_engine.create ~scene:(fun () -> scene) ~scale:(fun () -> scale) ~store:(fun () -> store));
      Lui_host.set_reduced_motion (A.host surface) true;
      let registry=Lui_extension.registry () in
      Logseq_el.register_all registry;Logseq_katex.register registry;Logseq_codemirror.register registry;Logseq_editor.register registry;
      let app=Lui_app.create_with_extensions (A.backend surface (profile MacOS GenericHost)) registry
        {Model.initial with route;left_sidebar_open=true} (fun _ next -> next)
        (fun _ source _ -> Chrome.shell source) in
      Runtime.read_model:=(fun () -> Lui_app.model app);
      Runtime.app_send:=(fun action -> Lui_app.send app (Update.update (Lui_app.model app) action));
      Runtime.app_flush:=(fun () -> ignore (Lui_app.flush app));
      Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
        ignore (Lui_app.start app);ignore (Lui_app.flush app);
        let refresh ()=ignore (Lui_app.flush app);ignore (A.store_changed surface);ignore (A.repaint surface) in
        refresh ();
        let find name=List.find (fun id -> Lui_store.string_prop store id "accessibility-identifier"=Some name)
          (Lui_store.preorder store) in
        let left=find "left-sidebar" and detail=find "left-container" and right=find "right-sidebar"
        and fps=find "native-performance-fps" and toggle=find "native-performance-toggle"
        and more=find "toolbar-dots-btn" and right_toggle=find "rs-toggle" in
        Lui_store.apply_op store (SetProp(detail,BackgroundValue,StringValue "#123456"));
        let rect id=W.Rects.get (A.rects surface) id in
        let bounded width r=r.Lui_scene.x>= -.0.1 && r.x+.r.w<=width*.scale+.0.1
          && r.y>= -.0.1 && r.y+.r.h<=720.*.scale+.0.1 in
        let set_model f=ignore (Lui_app.send app (f (Lui_app.model app)));refresh () in
        List.iter (fun width ->
          Host.set_window_size width 720.;Platform.emit_event "resize" (Js.Json.JObject []);
          Lui_host.resize (A.host surface) ~width:(int_of_float (width*.scale)) ~height:(int_of_float (720.*.scale)) ~scale;
          List.iter (fun (left_open,right_open) ->
            set_model (fun model -> {model with left_sidebar_open=left_open;right_sidebar_open=right_open});
            let tag=Printf.sprintf "width=%.0f scale=%.0f left=%b right=%b" width scale left_open right_open in
            expect ("Diagnostics are clipped: "^tag) (bounded width (rect fps) && bounded width (rect toggle));
            expect ("More control is clipped: "^tag) (bounded width (rect more));
            (* Master keeps rs-toggle visible from ~500px (was LUI 640). *)
            expect ("Right-toggle visibility differs across hosts: "^tag)
              (((rect right_toggle).w>0.)=(width>=500.));
            expect "Metrics controls remount during shell resize" (find "native-performance-toggle"=toggle);
            let status=List.find_opt (fun id -> Lui_store.string_prop store id "accessibility-identifier"
              =Some "native-performance-bar") (Lui_store.preorder store) in
            expect "Native diagnostics must reserve their own status row" (status<>None);
            Option.iter (fun status ->
              let bar=rect status and content=rect (find "main-content-container") in
              expect ("Status row overlaps scrolling content: "^tag) (content.y+.content.h<=bar.y+.0.1);
              expect ("Status row misses the bottom edge: "^tag) (abs_float (bar.y+.bar.h-.720.*.scale)<0.1)) status;
            if width<640. then begin
              expect ("Small left dock still consumes the detail frame: "^tag)
                (abs_float (rect detail).x<0.1 && abs_float ((rect detail).w-.width*.scale)<0.1);
              expect ("Small right dock still consumes space: "^tag) ((rect right).w<0.1);
              if left_open then begin
                let inner=List.find (fun id -> Lui_store.string_prop store id "style-class"
                  =Some "left-sidebar-inner as-container") (Lui_store.preorder store) in
                expect ("Overlay sidebar does not retain its 74-percent panel: "^tag)
                  (abs_float ((rect inner).w/.scale-.(Float.round (width*.0.74)-.1.))<=1.);
                expect ("Overlay sidebar does not cover the detail frame: "^tag)
                  (abs_float ((rect left).w-.width*.scale)<0.1);
                Lui_paint.paint {Lui_paint.default_hooks with color_of=Theme_vars.color_of;
                  layout=(fun id -> Lui_paint.placement_of_rect (rect id))}
                  store scene ~width:(int_of_float (width*.scale)) ~height:(int_of_float (720.*.scale))
                  ~scale ~clear:(Lui_scene.color 255 255 255 255);
                let panel=rect inner and ops=scene.Lui_scene.ops in
                expect ("Overlay sidebar surface is transparent: "^tag)
                  (List.exists (function Lui_scene.Fill f -> f.frect=panel && f.fcolor.a=255 && f.fopacity=1.
                    | _ -> false) ops);
                let x=panel.x+.panel.w/.2. and y=panel.y+.panel.h*.0.8 in
                let final=List.fold_left (fun result -> function
                  | Lui_scene.Fill f when f.fcolor.a=255 && f.fopacity=1.
                    && x>=f.frect.x && x<f.frect.x+.f.frect.w
                    && y>=f.frect.y && y<f.frect.y+.f.frect.h -> Some f.fcolor
                  | _ -> result) None ops in
                expect ("Detail paints over the overlay sidebar: "^tag)
                  (final=Theme_vars.color_of "var(--left-sidebar-bg-color)")
              end
            end) [true,false;false,false;true,true;false,true])
          [1280.;360.;600.;639.;640.;800.;360.;1280.];
        set_model (fun model -> {model with left_sidebar_open=true;right_sidebar_open=false});
        Host.set_window_size 360. 720.;Platform.emit_event "resize" (Js.Json.JObject []);
        Lui_host.resize (A.host surface) ~width:(int_of_float (360.*.scale)) ~height:(int_of_float (720.*.scale)) ~scale;refresh ();
        let down=A.handle surface (W.Input.Button_down (340.,160.,W.Input.Left,1,W.Input.mods_none)) in
        let up=A.handle surface (W.Input.Button_up (340.,160.,W.Input.Left,W.Input.mods_none)) in
        let actions=down @ up in
        List.iter (function W.Dispatch event -> ignore (Lui_app.dispatch_event app event) | _ -> ()) actions;
        refresh ();
        expect "Pressing the overlay shade must close the left sidebar" (not (Lui_app.model app).left_sidebar_open);
        let old_request= !Platform.host_request and requests=ref [] in
        Fun.protect ~finally:(fun () -> Platform.host_request:=old_request) (fun () ->
          Platform.host_request:=(fun request -> requests:=request::!requests);
          let r=rect toggle in
          let x=(r.x+.r.w/.2.)/.scale and y=(r.y+.r.h/.2.)/.scale in
          let down=A.handle surface (W.Input.Button_down (x,y,W.Input.Left,1,W.Input.mods_none)) in
          let up=A.handle surface (W.Input.Button_up (x,y,W.Input.Left,W.Input.mods_none)) in
          List.iter (function W.Dispatch event -> ignore (Lui_app.dispatch_event app event) | _ -> ()) (down @ up);
          refresh ();
          expect "The narrow diagnostics button must dispatch exactly one toggle"
            (!requests=["native-performance-toggle\n{}"])));
      expect "Narrow shell disposal leaks a metrics subscription"
        (Hashtbl.length Platform.native_performance_listeners=subscriptions))
      [Model.Home;Model.Page "header-fixture"]) [1.;2.]);
  List.iter prerr_endline (List.rev !failures);
  check "Native narrow shell frames, header and overlay dismissal" (!failures=[]);
  print_endline "native narrow shell frames, header and overlay dismissal: OK")

let () =
  let old_mode= !Theme_vars.mode and old_accent= !Theme_vars.accent in
  let light=Hashtbl.copy Theme_vars.light_overrides and dark=Hashtbl.copy Theme_vars.dark_overrides in
  let failures=ref [] in
  let expect name condition=if not condition then failures:=name::!failures in
  let install mode extra =
    let snapshot=Ui_theme.snapshot mode in
    Theme_vars.install_snapshot (Yojson.Safe.to_string (`Assoc
      ["mode",`String (if mode=Ui_theme.Dark then "dark" else "light");
       "vars",`Assoc (List.map (fun (name,value) -> name,`String value) (snapshot.vars @ extra))])) in
  Fun.protect ~finally:(fun () ->
    List.iter (fun (target,saved) -> Hashtbl.clear target;Hashtbl.iter (Hashtbl.replace target) saved)
      [Theme_vars.light_overrides,light;Theme_vars.dark_overrides,dark];
    Theme_vars.accent:=old_accent;Theme_vars.rebuild Lui_theme.Light;Theme_vars.rebuild Lui_theme.Dark;
    Theme_vars.set_dark (old_mode=Lui_theme.Dark)) (fun () ->
    List.iter (fun mode ->
      install mode [];Theme_vars.set_dark (mode=Ui_theme.Dark);
      List.iter (fun accent ->
        Theme_vars.set_accent accent;
        expect (Printf.sprintf "Sidebar CSS surface is missing for %s/%S"
          (if mode=Ui_theme.Dark then "dark" else "light") accent)
          (match Theme_vars.color_of "var(--left-sidebar-bg-color)" with
           | Some color -> color.a=255 | None -> false)) Ui_theme_css.accents)
      [Ui_theme.Light;Ui_theme.Dark];
    Theme_vars.set_accent "tomato";Theme_vars.set_dark false;
    install Ui_theme.Light ["--rx-mauve-02","hsl(120 100% 25%)"];
    expect "Application CSS aliases must inherit the computed body custom properties"
      (Theme_vars.color_of "var(--left-sidebar-bg-color)"=Some (Lui_scene.color 0 128 0 255)));
  List.iter prerr_endline (List.rev !failures);
  check "Native application CSS surfaces across every accent" (!failures=[]);
  print_endline "native application CSS surfaces across every accent: OK"

let () =
  let root = Filename.temp_file "native-import-root-" "" in
  Unix.unlink root;
  Unix.mkdir root 0o700;
  let rec remove_tree path =
    if Sys.file_exists path then begin
      if Sys.is_directory path then begin
        Array.iter (fun name -> remove_tree (Filename.concat path name))
          (Sys.readdir path);
        Unix.rmdir path
      end else Unix.unlink path
    end
  in
  Fun.protect ~finally:(fun () -> remove_tree root) (fun () ->
    let mkdir path = Unix.mkdir path 0o700 in
    let write path =
      Out_channel.with_open_bin path (fun channel -> output_string channel "x")
    in
    mkdir (Filename.concat root "assets");
    mkdir (Filename.concat root "assets/.archive");
    mkdir (Filename.concat root ".archive");
    mkdir (Filename.concat root "pages");
    mkdir (Filename.concat root "pages/project.v2");
    mkdir (Filename.concat root "node_modules");
    write (Filename.concat root "assets/.archive/photo.png");
    write (Filename.concat root ".archive/page.md");
    write (Filename.concat root "pages/project.v2/page.md");
    write (Filename.concat root "node_modules/page.md");
    let errors = ref [] in
    let files = Host_requests.files_below root root errors [] in
    let paths =
      List.filter_map
        (function
          | `Assoc fields -> (
              match List.assoc_opt "relative-path" fields with
              | Some (`String path) -> Some path
              | _ -> None)
          | _ -> None)
        files
    in
    check "Directory import keeps files below hidden asset directories"
      (List.mem "assets/.archive/photo.png" paths);
    check "Directory import skips root hidden directories"
      (not (List.mem ".archive/page.md" paths));
    check "Directory import keeps pages below dotted folders"
      (List.mem "pages/project.v2/page.md" paths);
    check "Directory import skips node_modules"
      (not (List.mem "node_modules/page.md" paths));
    check "Readable directory import enumeration has no errors" (!errors = []);

    let open Sqlite3 in
    let& writer = db_open (Filename.concat root "db.sqlite") in
    Rc.check (exec writer {|
      PRAGMA journal_mode=WAL;
      PRAGMA wal_autocheckpoint=0;
      CREATE TABLE edits (id INTEGER);
      PRAGMA wal_checkpoint(TRUNCATE);
      INSERT INTO edits VALUES (1);
      BEGIN;
      INSERT INTO edits VALUES (2);
    |});
    let database =
      Host_requests.files_below ~db_graph:true root root errors []
      |> List.find (fun file -> Host_requests.jstr_opt "relative-path" file = Some "db.sqlite")
      |> Js.Json.of_yojson
    in
    let restored = Filename.concat root "restored.sqlite" in
    (match (Browser_ui.file_buffer database).Js.Promise.state with
     | Js.Promise.Resolved payload ->
         Out_channel.with_open_bin restored (fun channel -> output_bytes channel payload)
     | Js.Promise.Rejected error -> raise error
     | Js.Promise.Pending -> failwith "Expected a synchronous native database read");
    (* Like the worker, allow SQLite to create WAL sidecars for the restored copy. *)
    let& recovered = db_open ~mode:`NO_CREATE restored in
    let edits = ref [] in
    Rc.check (exec_not_null_no_headers recovered "SELECT id FROM edits"
      ~cb:(fun row -> edits := row.(0) :: !edits));
    check "Graph recovery includes only committed WAL edits" (!edits = ["1"]));
  print_endline "native directory import path filtering: OK"

let () = with_test_entry (fun () ->
  let store = Lui_store.create () and errors = ref [] in
  let module W = Lui_window in
  let ui = W.Ui.create () and rects = W.Rects.create () in
  let expect message condition = if not condition then errors := message :: !errors in
  let backend = { backend_profile = profile LinuxOS GenericHost
                ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) } in
  let registry = Lui_extension.registry () in
  Logseq_codemirror.register registry;
  let events = ref [] in
  let read_fence markdown =
    match Render.src_block_with_save markdown with
    | Some (_, source, save_source, _) -> source, save_source
    | None -> failwith "Could not parse a Markdown CRLF code fence"
  in
  let initial = "```calc\r\n1+1\r\n```" in
  let app = Lui_app.create_with_extensions backend registry initial
      (fun _ value -> value)
      (fun _context markdown _ ->
         let open Lui_elements in
         row
           [ reactive
               (fun markdown ->
                 let value, _ = read_fence markdown in
                 Logseq_codemirror.cm ~uuid:"calc-key" ~lang:"calc"
                   ~value ~source_role:"block"
                   ~on_event:(fun ~name ~value ~key ->
                     events := (name, value, key) :: !events)
                   ())
               markdown ])
  in
  Fun.protect ~finally:(fun () ->
    Logseq_codemirror.dispose_mounted ();
    ignore (Lui_app.dispose app)) (fun () ->
    ignore (Lui_app.start app);
    ignore (Lui_app.flush app);
    let connect () =
      Logseq_codemirror.connect_mounted ~application:(Lui_app.runtime app) ui store
        ~window_focused:(fun () -> true) ~with_entry:(fun run -> run ())
    in
    connect ();
    let textarea =
      List.find_opt
        (fun id -> Lui_store.kind store id = "textarea")
        (Lui_store.preorder store)
    in
    expect "Native Shift-Enter test did not mount a textarea" (textarea <> None);
    (match textarea with
     | Some textarea ->
         let input event =
           let previous_events = !events in
           W.Ui.handle ui store rects event
           |> List.iter (function
               | W.Dispatch event -> ignore (Lui_app.dispatch_event app event)
               | _ -> ());
           match !events with
           | ("input", Some source, _) :: _ when !events != previous_events ->
               let caret = W.Ui.caret ui and anchor = W.Ui.sel_anchor ui in
               let _, save_source = read_fence (Lui_app.model app) in
               let markdown = save_source source in
               ignore (Lui_app.send app markdown);
               ignore (Lui_app.flush app);
               let saved_source, _ = read_fence markdown in
               expect "The mounted textarea receives the saved code source"
                 (Lui_store.string_prop store textarea "text" = Some saved_source);
               connect ();
               expect "Code source model update preserves the native selection"
                 (W.Ui.caret ui = caret && W.Ui.sel_anchor ui = anchor)
           | _ -> ignore (Lui_app.flush app)
         in
         let ctrl = { W.Input.mods_none with ctrl = true } in
         let shifted_ctrl = { ctrl with shift = true } in
         W.Ui.set_focused ui store textarea;
         expect "The closing CRLF is outside the Markdown code source"
           (W.Ui.shadow ui = "1+1");
         input (W.Input.Paste "\n2+3");
         expect "Adding a line to a one-line CRLF fence preserves CRLF"
           (Lui_app.model app = "```calc\r\n1+1\r\n2+3\r\n```");
         input (W.Input.Paste "\n4");
         input (W.Input.Key_down (W.Input.Other 29, ctrl, false));
         expect "Undo removes the last paste" (W.Ui.shadow ui = "1+1\n2+3");
         input (W.Input.Key_down (W.Input.Other 29, shifted_ctrl, false));
         expect "Shift-Ctrl-Z redoes the paste with older undo history remaining"
           (W.Ui.shadow ui = "1+1\n2+3\n4");
         expect "Native input exports the original CRLF line separator"
           (List.nth_opt !events 0 = Some ("input", Some "1+1\r\n2+3\r\n4", None));
         input (W.Input.Key_down
           (W.Input.Return, { W.Input.mods_none with shift = true }, false))
     | None -> ());
    let shift_enter_events =
      List.filter
        (fun event ->
          match event with
          | "key", _, Some "Shift-Enter" -> true
          | _ -> false)
        !events
    in
    expect "Native textarea Shift-Enter did not emit exactly one cm key event"
      (shift_enter_events = [ "key", Some "1+1\r\n2+3\r\n4", Some "Shift-Enter" ]);
    List.iter prerr_endline (List.rev !errors);
    check "Native Shift-Enter cm-event mapping" (!errors = []));
  print_endline "native Shift-Enter cm-event mapping: OK")

let () = with_test_entry (fun () ->
  let module W = Lui_window in
  let store = Lui_store.create () in
  let ui = W.Ui.create () and rects = W.Rects.create () in
  let backend = { backend_profile = profile LinuxOS GenericHost
                ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) } in
  let registry = Lui_extension.registry () in
  Logseq_codemirror.register registry;
  let published = ref [] in
  let app = Lui_app.create_with_extensions backend registry ()
      (fun () _ -> ())
      (fun _ _ _ -> Lui_elements.row
        [Logseq_codemirror.cm ~uuid:"bracket-pairs" ~lang:"JavaScript"
           ~value:"" ~source_role:"block"
           ~on_event:(fun ~name ~value ~key:_ ->
             if name = "input" then Option.iter (fun source ->
               published := source :: !published) value)
           ()]) in
  Fun.protect ~finally:(fun () ->
    Logseq_codemirror.dispose_mounted ();
    ignore (Lui_app.dispose app)) (fun () ->
    ignore (Lui_app.start app);
    ignore (Lui_app.flush app);
    Logseq_codemirror.connect_mounted ~application:(Lui_app.runtime app) ui store
      ~window_focused:(fun () -> true) ~with_entry:(fun run -> run ());
    let node = List.find (fun id -> Lui_store.kind store id = "textarea")
        (Lui_store.preorder store) in
    W.Ui.set_focused ui store node;
    let input event = ignore (W.Ui.handle ui store rects event) in
    let prefix = "// café 😀\n" in
    let paired = prefix ^ "()" in
    input (W.Input.Paste prefix);
    input (W.Input.Text_input "(");
    check "Typing an opener pairs it with the caret inside the pair"
      (W.Ui.shadow ui = paired && W.Ui.caret ui = String.length prefix + 1);
    check "Typing an opener publishes the paired source"
      (!published = [paired; prefix]);
    input (W.Input.Text_input ")");
    check "Typing a generated closer skips it"
      (W.Ui.shadow ui = paired && W.Ui.caret ui = String.length paired);
    input (W.Input.Text_input "[");
    input (W.Input.Key_down (W.Input.Backspace, W.Input.mods_none, false));
    check "Backspace between a bracket pair removes both brackets"
      (W.Ui.shadow ui = paired && W.Ui.caret ui = String.length paired);
    check "Bracket edits publish the resulting source, while closer skips do not"
      (List.rev !published = [prefix; paired; paired ^ "[]"; paired]);
    let array = paired ^ ";\nconst items = [" in
    input (W.Input.Paste ";\nconst items = ");
    input (W.Input.Text_input "[");
    input (W.Input.Key_down (W.Input.Return, W.Input.mods_none, false));
    let expanded = array ^ "\n  \n]" in
    check "Enter between square brackets opens an indented line and publishes it"
      (W.Ui.shadow ui = expanded
       && W.Ui.caret ui = String.length array + 3
       && List.hd !published = expanded));
  print_endline "native code bracket pairing: OK")

let () = with_test_entry (fun () ->
  let module W = Lui_window in
  let store = Lui_store.create () in
  let ui = W.Ui.create () and rects = W.Rects.create () in
  let backend = { backend_profile = profile LinuxOS GenericHost
                ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) } in
  let registry = Lui_extension.registry () in
  Logseq_codemirror.register registry;
  let source = "function f() {\nreturn 1;\n}" in
  let published = ref [] in
  let on_event ~name ~value ~key:_ =
    if name = "input" then Option.iter (fun text -> published := text :: !published) value
  in
  let app = Lui_app.create_with_extensions backend registry ()
      (fun () _ -> ())
      (fun _ _ _ -> Lui_elements.row
        [ Logseq_codemirror.cm ~uuid:"code-indent" ~lang:"JavaScript" ~value:source
            ~on_event ()
        ; Logseq_codemirror.cm ~uuid:"plain-indent" ~value:"  first\nx"
            ~on_event ()
        ; Logseq_codemirror.cm ~uuid:"python-indent" ~lang:"Python" ~value:"if True"
            ~on_event () ]) in
  Fun.protect ~finally:(fun () ->
    Logseq_codemirror.dispose_mounted ();
    ignore (Lui_app.dispose app)) (fun () ->
    ignore (Lui_app.start app);
    ignore (Lui_app.flush app);
    Logseq_codemirror.connect_mounted ~application:(Lui_app.runtime app) ui store
      ~window_focused:(fun () -> true) ~with_entry:(fun run -> run ());
    let node = List.find (fun id -> Lui_store.kind store id = "textarea")
        (Lui_store.preorder store) in
    W.Ui.set_focused ui store node;
    let key key mods = ignore (W.Ui.handle ui store rects (W.Input.Key_down (key, mods, false))) in
    let plain = W.Input.mods_none in
    let shift = { plain with shift = true } and ctrl = { plain with ctrl = true } in
    let expect node label text =
      check label (W.Ui.focused ui = node && W.Ui.shadow ui = text
                   && (match !published with saved :: _ -> saved = text | [] -> false))
    in
    key W.Input.Home plain;
    key W.Input.Tab plain;
    expect node "Tab inserts a literal tab at the caret" ("\t" ^ source);
    key (W.Input.Other 29) ctrl;
    key (W.Input.Other 4) ctrl;
    key W.Input.Tab plain;
    expect node "Tab indents every selected line" "  function f() {\n  return 1;\n  }";
    key W.Input.Tab shift;
    let reindented = "function f() {\n  return 1;\n}" in
    expect node "Shift-Tab applies syntax indentation to the selection" reindented;
    let events = !published in
    key W.Input.Tab shift;
    expect node "A no-op Shift-Tab stays in the code block" reindented;
    check "A no-op Shift-Tab does not publish a new edit" (!published == events);
    let replace_source text =
      key (W.Input.Other 4) ctrl;
      ignore (W.Ui.handle ui store rects (W.Input.Paste text))
    in
    let brace = "function café() {" in
    replace_source (brace ^ "\n  return 1;\n}");
    let before_enter = !published in
    let end_of_line = String.length brace in
    ignore (W.Ui.set_selection ui store node
      ~anchor:end_of_line ~caret:end_of_line);
    key W.Input.Return plain;
    let after_enter = brace ^ "\n  \n  return 1;\n}" in
    expect node (Printf.sprintf "Enter after an opening brace inserts an indented line (got %S)"
      (W.Ui.shadow ui)) after_enter;
    check "Enter leaves the caret after its indentation and publishes one edit"
      (W.Ui.caret ui = end_of_line + 3 && !published = after_enter :: before_enter);
    replace_source "function f() {\n \n}";
    ignore (W.Ui.set_selection ui store node ~anchor:16 ~caret:16);
    key W.Input.Tab shift;
    expect node "Shift-Tab indents the blank line under the caret" "function f() {\n  \n}";
    replace_source "function f() {\n\treturn 1;\n}";
    key (W.Input.Other 4) ctrl;
    key W.Input.Tab plain;
    expect node "Tab adds columns to a selected line with a leading tab"
      "  function f() {\n      return 1;\n  }";
    let pasted_line = "\u{00A0}return 1;\n" in
    replace_source (pasted_line ^ "next();");
    ignore (W.Ui.set_selection ui store node ~anchor:0 ~caret:(Lui_text.utf16_length pasted_line));
    key W.Input.Tab plain;
    expect node "Tab normalizes pasted whitespace and leaves the next line untouched"
      "   return 1;\nnext();";
    let plain_node = List.find
      (fun id -> id <> node && Lui_store.kind store id = "textarea")
      (Lui_store.preorder store) in
    W.Ui.set_focused ui store plain_node;
    ignore (W.Ui.set_selection ui store plain_node ~anchor:9 ~caret:9);
    key W.Input.Tab shift;
    expect plain_node "Shift-Tab without a language copies previous indentation" "  first\n  x";
    let python_node = List.find
      (fun id -> id <> node && id <> plain_node && Lui_store.kind store id = "textarea")
      (Lui_store.preorder store) in
    W.Ui.set_focused ui store python_node;
    key W.Input.End plain;
    ignore (W.Ui.handle ui store rects (W.Input.Text_input ":"));
    key W.Input.Return plain;
    let python_body = "if True:\n  " in
    expect python_node "Enter indents the Python body after a header" python_body;
    check "Python Enter puts the caret before the body"
      (W.Ui.caret ui = String.length python_body);
    key (W.Input.Other 29) ctrl;
    expect python_node "Undo groups Enter with adjacent typing" "if True";
    ignore (W.Ui.handle ui store rects (W.Input.Paste ":"));
    key W.Input.Return plain;
    expect python_node "Enter indents after paste" python_body;
    key (W.Input.Other 29) ctrl;
    expect python_node "Undo of Enter preserves the preceding paste" "if True:");
  print_endline "native code indentation: OK")

let () = with_test_entry (fun () ->
  let module W = Lui_window in
  let uuid = "code-autosave-caret" in
  let save_source =
    match Render.src_block_with_save "```\ninitial\n```" with
    | Some (_, _, save_source, _) -> save_source
    | None -> failwith "Expected a Markdown code fence"
  in
  let store = Lui_store.create () in
  let ui = W.Ui.create () and rects = W.Rects.create () in
  let backend = { backend_profile = profile LinuxOS GenericHost
                ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) } in
  let registry = Lui_extension.registry () in
  Logseq_codemirror.register registry;
  let app = Lui_app.create_with_extensions backend registry ""
      (fun _ source -> source)
      (fun _ source _ ->
        let open Lui_elements in
        row [reactive (fun value ->
          row
            [ Logseq_codemirror.cm ~key:"code" ~uuid ~value
                ~on_event:(fun ~name ~value ~key:_ ->
                  match name, value with
                  | "input", Some next ->
                      ignore (Outliner_ops.accept_save uuid (save_source next))
                  | _ -> ())
                ()
            ; Logseq_codemirror.cm ~key:"duplicate" ~uuid ~value () ]) source]) in
  let connect () =
    Logseq_codemirror.connect_mounted ~application:(Lui_app.runtime app) ui store
      ~pending_autosave_revision:Outliner_ops.pending_autosave_revision
      ~window_focused:(fun () -> true) ~with_entry:(fun run -> run ())
  in
  Fun.protect ~finally:(fun () ->
    Outliner_ops.invalidate_autosave uuid;
    Logseq_codemirror.dispose_mounted ();
    ignore (Lui_app.dispose app)) (fun () ->
    ignore (Lui_app.start app);
    ignore (Lui_app.flush app);
    connect ();
    let node, duplicate =
      match List.filter (fun id -> Lui_store.kind store id = "textarea")
              (Lui_store.preorder store) with
      | [node; duplicate] -> node, duplicate
      | _ -> failwith "Expected two native code textareas"
    in
    W.Ui.set_focused ui store node;
    let input event = ignore (W.Ui.handle ui store rects event) in
    let publish_saved source =
      ignore (Lui_app.send app source);
      ignore (Lui_app.flush app);
      connect ()
    in
    let prefix = "root\n    value = " in
    input (W.Input.Paste (prefix ^ "x"));
    input (W.Input.Key_down (W.Input.Backspace, W.Input.mods_none, false));
    input (W.Input.Text_input "[");
    publish_saved (prefix ^ "x");
    check "A duplicate code editor must receive the saved update while another pane is editing"
      (Logseq_codemirror.projected_text duplicate = Some (prefix ^ "x"));
    Outliner_ops.invalidate_autosave uuid;
    publish_saved (prefix ^ "[]");
    input (W.Input.Text_input "z");
    check "An older code autosave must preserve the caret inside a newer pair"
      (W.Ui.shadow ui = prefix ^ "[z]"
       && W.Ui.caret ui = String.length prefix + 2);
    Outliner_ops.invalidate_autosave uuid;
    publish_saved (prefix ^ "[external]");
    check "A model change after autosave must reach the editor"
      (W.Ui.shadow ui = prefix ^ "[external]"));
  print_endline "native code caret across autosave: OK")

let () = with_test_entry (fun () ->
  let module W = Lui_window in
  let store = Lui_store.create () in
  let ui = W.Ui.create () and rects = W.Rects.create () in
  let backend = { backend_profile = profile LinuxOS GenericHost
                ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) } in
  let registry = Lui_extension.registry () in
  Logseq_codemirror.register registry;
  let source = "[\"😀\" ]" in
  let app = Lui_app.create_with_extensions backend registry ()
      (fun () _ -> ())
      (fun _ _ _ -> Lui_elements.row
        [Logseq_codemirror.cm ~uuid:"bracket-ink" ~lang:"Clojure" ~value:source ()]) in
  Fun.protect ~finally:(fun () ->
    Logseq_codemirror.dispose_mounted ();
    ignore (Lui_app.dispose app)) (fun () ->
    ignore (Lui_app.start app);
    ignore (Lui_app.flush app);
    let window_focused = ref true in
    Logseq_codemirror.connect_mounted ~application:(Lui_app.runtime app) ui store
      ~window_focused:(fun () -> !window_focused) ~with_entry:(fun run -> run ());
    let node = List.find (fun id -> Lui_store.kind store id = "textarea")
        (Lui_store.preorder store) in
    let color_of = Theme_vars.color_of in
    let foreground = Option.get (color_of "foreground") in
    let inks () =
      Option.get (Text_engine.code_ink ~color_of ~node ~foreground ~folding:None source) in
    let original_ink = inks () in
    W.Ui.set_focused ui store node;
    let left () =
      ignore (W.Ui.handle ui store rects
        (W.Input.Key_down (W.Input.Arrow_left, W.Input.mods_none, false)))
    in
    left ();
    let focused_ink = inks () in
    let close = String.length source - 1 in
    check "Both bracket glyphs use the matching ink next to the closing bracket"
      (focused_ink 0 <> original_ink 0 && focused_ink 0 = focused_ink close);
    window_focused := false;
    Logseq_codemirror.sync_window_focus ();
    check "Window blur clears bracket ink" (inks () 0 = original_ink 0);
    window_focused := true;
    Logseq_codemirror.sync_window_focus ();
    left ();
    left ();
    left ();
    check "The opening quote of a balanced string retains its syntax ink"
      (W.Ui.caret ui = 2 && inks () 1 = original_ink 1));
  print_endline "native Lisp bracket ink: OK")

let () = with_test_entry (fun () ->
  let module W = Lui_window in
  let store = Lui_store.create () in
  let ui = W.Ui.create () and rects = W.Rects.create () in
  let backend = { backend_profile = profile LinuxOS GenericHost
                ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) } in
  let registry = Lui_extension.registry () in
  Logseq_codemirror.register registry;
  let prefix = "let x = \"" in
  let source = prefix ^ "😀hello\";\nlet y = 42" in
  let app = Lui_app.create_with_extensions backend registry ()
      (fun () _ -> ())
      (fun _ _ _ -> Lui_elements.row
        [Logseq_codemirror.cm ~uuid:"ime-syntax-ink" ~lang:"JavaScript" ~value:source ()]) in
  Fun.protect ~finally:(fun () ->
    Logseq_codemirror.dispose_mounted ();
    ignore (Lui_app.dispose app)) (fun () ->
    ignore (Lui_app.start app);
    ignore (Lui_app.flush app);
    Logseq_codemirror.connect_mounted ~application:(Lui_app.runtime app) ui store
      ~window_focused:(fun () -> true) ~with_entry:(fun run -> run ());
    let node = List.find (fun id -> Lui_store.kind store id = "textarea")
        (Lui_store.preorder store) in
    let scene = Lui_scene.create
      ~mask_atlas:(Lui_scene.Atlas.create ~bpp:1 ~w:512 ~h:512)
      ~color_atlas:(Lui_scene.Atlas.create ~bpp:4 ~w:512 ~h:512) in
    let engine = Text_engine.create ~scene:(fun () -> scene) ~scale:(fun () -> 1.)
      ~store:(fun () -> store) in
    Text_engine.bind_input engine ui;
    let region = Lui_scene.rect 0. 0. 400. 100. in
    Hashtbl.replace rects node region;
    W.Ui.set_focused ui store node;
    ignore (W.Ui.set_selection ui store node ~anchor:(String.length prefix)
      ~caret:(String.length (prefix ^ "😀")));
    let color_of = Theme_vars.color_of in
    let foreground = Option.get (color_of "foreground") in
    let ink style = Option.get (Option.bind (Text_engine.code_color style) color_of) in
    let syntax_ink_present () =
      Lui_scene.reset scene ~width:400 ~height:100 ~scale:1. ~clear:foreground;
      ignore (Text_engine.control_text_ops engine ~ui ~color_of node region foreground source);
      let colors = List.map (fun (glyph : Lui_scene.glyph) -> glyph.gcolor) scene.glyphs in
      let keyword = ink "keyword" and number = ink "number" in
      match colors with
      | last :: previous :: _ ->
          last = number && previous = number
          && List.length (List.filter ((=) keyword) colors) = 6
      | _ -> false
    in
    check "The original JavaScript keywords and number have syntax ink" (syntax_ink_present ());
    check "The IME starts with one non-BMP character selected"
      (W.Ui.sel_anchor ui = String.length prefix && W.Ui.caret ui = String.length (prefix ^ "😀"));
    ignore (W.Ui.handle ui store rects (W.Input.Text_editing ("日本語", 3, 0)));
    check "The preedit replaces a selected emoji only in the display buffer"
      (W.Ui.marked ui = "日本語" && W.Ui.shadow ui = source);
    check "IME preedit preserves syntax ink on both sides of the replacement"
      (syntax_ink_present ()));
  print_endline "native code IME syntax ink: OK")

let () =
  let module State = Codemirror_ml_state in
  let module Highlight = Native_code_highlight in
  let source =
    "struct UserType(i32); type i32 = u64; use std::primitive::i32;\n\
     fn probe(value: &str, other: Option<UserType>) -> i32 {\n\
       let Some(UserType(_)) = other else { return 0; };\n\
       let result = if true { Ok(Some(1)) } else { Err(0) };\n\
       let mut buffer = result;\n\
       let (left, right) = buffer;\n\
       let /* comment */ after_comment = right;\n\
       let mut\n\
         split = left;\n\
       if let mut matched @ Some(_) = other { use_value(matched); }\n\
       while let mut repeated @ Some(_) = other { use_value(repeated); }\n\
       match other { Some(_) => (), None => () }; // None\n\
       let\n\
         None = other else { return 0; };\n\
       let\n\
         mut Some = other;\n\
       let mut i32 = vec![0 as i32]; i32::MAX\n\
     }" in
  let state = State.Editor_state.create
      ~doc:(State.Change_set.String (State.Utf16.of_utf8 source))
      ~extensions:(Highlight.extension "Rust") () in
  let tree = Codemirror_ml_language.Language.syntax_tree state in
  let types = Highlight.spans tree source
    |> Array.to_list
    |> List.filter_map (fun (span : Native_code_backend.highlight_span) ->
        match String.sub source span.first (span.last - span.first) with
        | ("str" | "i32" | "u64" | "Option" | "UserType"
          | "Some" | "None" | "Ok" | "Err" | "// None"
          | "result" | "buffer" | "left" | "right" | "after_comment" | "split"
          | "matched" | "repeated") as token ->
            Some (token, span.style)
        | _ -> None) in
  check "Rust types, builtin variants and let bindings match Web syntax ink"
    (types = ["UserType", "def"; "i32", "atom"; "i32", "def"; "u64", "atom";
              "i32", "atom"; "str", "atom"; "Option", "atom"; "UserType", "variable";
              "i32", "atom"; "Some", "def"; "UserType", "variable";
              "result", "def"; "Ok", "builtin"; "Some", "builtin"; "Err", "builtin";
              "buffer", "def"; "result", "variable"; "left", "variable"; "right", "variable";
              "buffer", "variable"; "after_comment", "variable"; "right", "variable";
              "split", "variable"; "left", "variable";
              "matched", "def"; "Some", "builtin"; "matched", "variable";
              "repeated", "def"; "Some", "builtin"; "repeated", "variable";
              "Some", "builtin"; "None", "builtin"; "// None", "comment";
              "None", "builtin"; "Some", "builtin";
              "i32", "def"; "i32", "atom"; "i32", "atom"]);
  print_endline "native Rust type highlighting: OK"

let () =
  let module State = Codemirror_ml_state in
  let module Highlight = Native_code_highlight in
  let css = "#c00 { color: #c00; background: #11223388; content: \"#c00\"; /* #c00 */ }" in
  let expected_colors ~offset =
    [offset + String.index_from css 1 '#', "#c00";
     offset + String.index css '1' - 1, "#11223388"] in
  let check_colors language prefix =
    let source = prefix ^ css in
    let state = State.Editor_state.create
        ~doc:(State.Change_set.String (State.Utf16.of_utf8 source))
        ~extensions:(Highlight.extension language) () in
    let tree = Codemirror_ml_language.Language.syntax_tree state in
    let colors = Highlight.spans tree source
      |> Array.to_list
      |> List.filter_map (fun (span : Native_code_backend.highlight_span) ->
          if span.style = "atom" then
            Some (span.first, String.sub source span.first (span.last - span.first))
          else None) in
    check (language ^ " uses atom ink for hex values only")
      (colors = expected_colors ~offset:(String.length prefix))
  in
  List.iter (fun language -> check_colors language "") ["CSS"; "SCSS"; "Less"];
  check_colors "Slim" "css:\n  ";
  print_endline "native CSS hex highlighting: OK"

let () =
  let module State = Codemirror_ml_state in
  let module Highlight = Native_code_highlight in
  let source =
    "% 😀\n\
     -module(example).\n\
     -define(MSG(Name), {hello, Name}).\n\
     hello(Name) -> {?MODULE, ?LINE, ?MSG(Name)}.\n\
     literal() -> \"?MODULE\". % ?LINE" in
  let expected = ["?MODULE", "variable-2"; "?LINE", "variable-2"; "?MSG", "variable-2";
                  "\"?MODULE\"", "string"; "% ?LINE", "comment"] in
  List.iter (fun (language, source) ->
    let state = State.Editor_state.create
        ~doc:(State.Change_set.String (State.Utf16.of_utf8 source))
        ~extensions:(Highlight.extension language) () in
    let tree = Codemirror_ml_language.Language.syntax_tree state in
    let styles = Highlight.spans tree source
      |> Array.to_list
      |> List.filter_map (fun (span : Native_code_backend.highlight_span) ->
          let token = String.sub source span.first (span.last - span.first) in
          if List.mem_assoc token expected || span.style = "variable-2" then
            Some (token, span.style)
          else None) in
    check ("Erlang macro highlighting in " ^ language) (styles = expected))
    ["Erlang", source; "Markdown", "```erlang\n" ^ source ^ "\n```"];
  print_endline "native Erlang macro highlighting: OK"

let () =
  let module State = Codemirror_ml_state in
  let module Highlight = Native_code_highlight in
  let source = {|% 😀 -spec
-module(demo).
-export_type([id/0]).
-type id() :: integer().
-opaque user() :: {id(), binary()}.
-spec identity(id()) -> id().
identity(Id) -> {Id, "-spec", ?MODULE}.|} in
  let expected =
    ["% 😀 -spec", "comment"; "-module", "attribute"; "-export_type", "def";
     "-type", "def"; "-opaque", "def"; "-spec", "def"; "\"-spec\"", "string";
     "?MODULE", "variable-2"] in
  List.iter (fun (language, source) ->
    let state = State.Editor_state.create
        ~doc:(State.Change_set.String (State.Utf16.of_utf8 source))
        ~extensions:(Highlight.extension language) () in
    let tree = Codemirror_ml_language.Language.syntax_tree state in
    let styles = Highlight.spans tree source
      |> Array.to_list
      |> List.filter_map (fun (span : Native_code_backend.highlight_span) ->
          let token = String.sub source span.first (span.last - span.first) in
          if List.mem_assoc token expected || span.style = "def" then
            Some (token, span.style)
          else None) in
    check ("Erlang type directive highlighting in " ^ language ^ ": "
           ^ String.concat ", " (List.map (fun (token, style) -> token ^ "=" ^ style) styles))
      (styles = expected))
    ["Erlang", source; "Markdown", "```erlang\n" ^ source ^ "\n```"];
  print_endline "native Erlang type directive highlighting: OK"

let () =
  let module State = Codemirror_ml_state in
  let module Highlight = Native_code_highlight in
  let alpha_styles language source =
    let state = State.Editor_state.create
        ~doc:(State.Change_set.String (State.Utf16.of_utf8 source))
        ~extensions:(Highlight.extension language) () in
    let tree = Codemirror_ml_language.Language.syntax_tree state in
    Highlight.spans tree source
    |> Array.to_list
    |> List.filter_map (fun (span : Native_code_backend.highlight_span) ->
      if String.sub source span.first (span.last - span.first) = "alpha" then
        Some span.style
      else None)
  in
  check "Rust declaration names are definitions and calls are variables"
    (alpha_styles "Rust" "fn alpha() { alpha(); }" = ["def"; "variable"]);
  check "Go declaration names are variables"
    (alpha_styles "Go" "package main\nfunc alpha() {}" = ["variable"]);
  print_endline "native function declaration highlighting: OK"

let () =
  let module State = Codemirror_ml_state in
  let module Highlight = Native_code_highlight in
  let source =
    "type Record struct { Name string }\n\
     func count(values []int, _ *Record, _ io.Reader) int {\n\
       record := Record{Name: \"Name\"}\n\
       _ = record.Name\n\
       // 😀 len string Outer\n\
       _ = \"Outer\"\n\
       _ = make([]int, 0)\n\
       _ = new(struct{})\n\
     Outer:\n\
       for { if 0 == 1 { continue Outer }; break Outer }\n\
       goto Done\n\
     Done:\n\
       goto len\n\
     len:\n\
       goto nil\n\
     nil:\n\
       return len(append(values, minimum(values)))\n\
     }" in
  let expected = ["Record", "variable"; "Name", "variable"; "string", "keyword";
                  "count", "variable"; "int", "keyword"; "Record", "variable";
                  "io", "variable"; "Reader", "variable"; "int", "keyword";
                  "Record", "variable"; "Name", "variable";
                  "\"Name\"", "string"; "Name", "variable"; "// 😀 len string Outer", "comment";
                  "\"Outer\"", "string"; "make", "atom"; "int", "keyword";
                  "new", "atom"; "Outer", "variable"; "Outer", "variable";
                  "Outer", "variable"; "Done", "variable"; "Done", "variable";
                  "len", "atom"; "len", "atom"; "nil", "atom"; "nil", "atom";
                  "len", "atom"; "append", "atom";
                  "minimum", "variable"] in
  List.iter (fun (language, source) ->
    let state = State.Editor_state.create
        ~doc:(State.Change_set.String (State.Utf16.of_utf8 source))
        ~extensions:(Highlight.extension language) () in
    let tree = Codemirror_ml_language.Language.syntax_tree state in
    let spans = Highlight.spans tree source |> Array.to_list in
    check ("Go delimiters use the default foreground in " ^ language)
      (List.for_all (fun (span : Native_code_backend.highlight_span) -> span.style <> "bracket") spans);
    let styles = spans
      |> List.filter_map (fun (span : Native_code_backend.highlight_span) ->
          let token = String.sub source span.first (span.last - span.first) in
          if List.mem_assoc token expected then Some (token, span.style) else None) in
    check ("Go identifier highlighting in " ^ language) (styles = expected))
    ["Go", source; "Markdown", "```go\n" ^ source ^ "\n```"];
  print_endline "native Go identifier highlighting: OK"

let () =
  let module State = Codemirror_ml_state in
  let module Highlight = Native_code_highlight in
  let go = {|// 😀 := stays in the comment
package main

func sum(xs []int) int {
    total := 0
    for _, n := range xs { total += n }
    if note := ":="; note != "" { total = total + 1 }
    return total
}|} in
  let expected = ["// 😀 := stays in the comment", "comment";
                  "=", "operator"; "=", "operator"; "+=", "operator";
                  "=", "operator"; {|":="|}, "string"; "!=", "operator";
                  {|""|}, "string"; "=", "operator"; "+", "operator"] in
  List.iter (fun (language, source) ->
    let state = State.Editor_state.create
        ~doc:(State.Change_set.String (State.Utf16.of_utf8 source))
        ~extensions:(Highlight.extension language) () in
    let tree = Codemirror_ml_language.Language.syntax_tree state in
    let styles = Highlight.spans tree source |> Array.to_list
      |> List.filter_map (fun (span : Native_code_backend.highlight_span) ->
          match span.style with
          | "operator" | "string" | "comment" ->
              Some (String.sub source span.first (span.last - span.first), span.style)
          | _ -> None) in
    check ("Go short-declaration ink in " ^ language) (styles = expected))
    ["Go", go; "Markdown", "```go\n" ^ go ^ "\n```"];
  print_endline "native Go short-declaration highlighting: OK"

let () =
  let module State = Codemirror_ml_state in
  let module Highlight = Native_code_highlight in
  let go = {|// 😀 . and ... in a comment
package main

func log(out io.Writer, values ...any) {
    fmt.Fprintln(out, "...", 1.25, .5)
    fmt.Println(values...)
    switch n := len(values); n {
    case 1:
        ptr := &n
        _ = *ptr
    }
}|} in
  let expected = ["// 😀 . and ... in a comment", "comment";
                  ".", "number"; "...", "number";
                  ".", "number"; {|"..."|}, "string"; "1.25", "number"; ".5", "number";
                  ".", "number"; "...", "number"; "*", "operator"] in
  List.iter (fun (language, source) ->
    let state = State.Editor_state.create
        ~doc:(State.Change_set.String (State.Utf16.of_utf8 source))
        ~extensions:(Highlight.extension language) () in
    let tree = Codemirror_ml_language.Language.syntax_tree state in
    let styles = Highlight.spans tree source |> Array.to_list
      |> List.filter_map (fun (span : Native_code_backend.highlight_span) ->
          let token = String.sub source span.first (span.last - span.first) in
          match token with
          | "." | "..." | "*" | ":" | "1.25" | ".5"
          | {|"..."|} | "// 😀 . and ... in a comment" -> Some (token, span.style)
          | _ -> None) in
    check ("Go dot foreground in " ^ language) (styles = expected))
    ["Go", go; "Markdown", "```go\n" ^ go ^ "\n```"];
  print_endline "native Go dot highlighting: OK"

let () =
  let module State = Codemirror_ml_state in
  let module Highlight = Native_code_highlight in
  let go = {|// 😀 *Node in a comment
package main

type Node struct { next *Node }
func (n *Node) link(out **Node, other *Node) *Node {
    *out = other
    _ = 2 * 3
    _ = "*Node"
    return n.next
}|} in
  let expected = ["// 😀 *Node in a comment", "comment"]
                 @ List.init 8 (fun _ -> "*", "operator")
                 @ [{|"*Node"|}, "string"] in
  List.iter (fun (language, source) ->
    let state = State.Editor_state.create
        ~doc:(State.Change_set.String (State.Utf16.of_utf8 source))
        ~extensions:(Highlight.extension language) () in
    let tree = Codemirror_ml_language.Language.syntax_tree state in
    let styles = Highlight.spans tree source |> Array.to_list
      |> List.filter_map (fun (span : Native_code_backend.highlight_span) ->
          let token = String.sub source span.first (span.last - span.first) in
          if String.contains token '*' then Some (token, span.style) else None) in
    check ("Go pointer star foreground in " ^ language) (styles = expected))
    ["Go", go; "Markdown", "```go\n" ^ go ^ "\n```"];
  print_endline "native Go pointer highlighting: OK"

let () =
  let module State = Codemirror_ml_state in
  let module Highlight = Native_code_highlight in
  let source =
    "(defn transform [xs]\n\
       (clojure.core/map clojure.core/inc xs)\n\
       (user.tools/run! :user.tools/run!)\n\
       (if true (my-fn xs) (démo xs))\n\
       [my-fn démo 全map 🚀map]\n\
       \"clojure.core/map\"\n\
       (/ 6 2))\n\
     ; (clojure.core/map xs)" in
  let expected = ["defn", "keyword"; "clojure.core/map", "builtin";
                  "clojure.core/inc", "variable";
                  "user.tools/run!", "builtin"; ":user.tools/run!", "atom";
                  "if", "keyword"; "my-fn", "builtin"; "démo", "builtin";
                  "my-fn", "variable"; "démo", "variable";
                  "全map", "variable"; "🚀map", "variable";
                  "\"clojure.core/map\"", "string"; "/", "keyword";
                  "; (clojure.core/map xs)", "comment"] in
  List.iter (fun (language, source) ->
    let state = State.Editor_state.create
        ~doc:(State.Change_set.String (State.Utf16.of_utf8 source))
        ~extensions:(Highlight.extension language) () in
    let tree = Codemirror_ml_language.Language.syntax_tree state in
    let styles = Highlight.spans tree source
      |> Array.to_list
      |> List.filter_map (fun (span : Native_code_backend.highlight_span) ->
          let token = String.sub source span.first (span.last - span.first) in
          if List.mem_assoc token expected then Some (token, span.style) else None) in
    check ("Clojure call highlighting in " ^ language) (styles = expected))
    ["Clojure", source; "ClojureScript", source;
     "Markdown", "```clojure\n" ^ source ^ "\n```"];
  print_endline "native Clojure call highlighting: OK"

let () =
  let module State = Codemirror_ml_state in
  let module Highlight = Native_code_highlight in
  let source =
    "(defn answer [xs] (map inc xs))\n\
     [\"😀\" inc reduce inc' *print-length* clojure.core/inc :inc \"inc\" increment]\n\
     (comment\n  (map inc xs) \"😀\"\n  reduce) inc\n\
     [map全 全map inc]\n\
     (comment全 inc)\n\
     (map全😀 inc)\n\
     ['map #'reduce 16rFF]\n\
     ; inc" in
  let expected = ["map", "keyword"; "inc", "keyword"; "inc", "keyword";
                  "reduce", "keyword"; "inc'", "keyword"; "*print-length*", "keyword";
                  "clojure.core/inc", "variable";
                  ":inc", "atom"; "\"inc\"", "string"; "increment", "variable";
                  "comment\n  (map inc xs) \"😀\"\n  reduce", "comment";
                  "inc", "keyword"; "map全", "variable"; "全map", "variable"; "inc", "keyword";
                  "comment全", "builtin"; "inc", "keyword";
                  "map全😀", "builtin"; "inc", "keyword";
                  "map", "keyword"; "reduce", "keyword"; "16rFF", "number";
                  "; inc", "comment"] in
  List.iter (fun (language, source) ->
    let state = State.Editor_state.create
        ~doc:(State.Change_set.String (State.Utf16.of_utf8 source))
        ~extensions:(Highlight.extension language) () in
    let tree = Codemirror_ml_language.Language.syntax_tree state in
    let styles = Highlight.spans tree source
      |> Array.to_list
      |> List.filter_map (fun (span : Native_code_backend.highlight_span) ->
          let token = String.sub source span.first (span.last - span.first) in
          if List.mem_assoc token expected then
            Some (token, span.style)
          else None) in
    check ("Clojure core symbol highlighting in " ^ language) (styles = expected))
    ["Clojure", source; "ClojureScript", source;
     "Markdown", "```clojure\n" ^ source ^ "\n```"];
  print_endline "native Clojure core symbol highlighting: OK"

let () =
  let module State = Codemirror_ml_state in
  let module Highlight = Native_code_highlight in
  let source = {|; 😀 \space
(def chars [\space \a \u263A "\\a"])|} in
  let expected = [{|; 😀 \space|}, "comment"; {|\space|}, "string-2";
                  {|\a|}, "string-2"; {|\u263A|}, "string-2"; {|"\\a"|}, "string"] in
  List.iter (fun (language, source) ->
    let state = State.Editor_state.create
        ~doc:(State.Change_set.String (State.Utf16.of_utf8 source))
        ~extensions:(Highlight.extension language) () in
    let tree = Codemirror_ml_language.Language.syntax_tree state in
    let styles = Highlight.spans tree source
      |> Array.to_list
      |> List.filter_map (fun (span : Native_code_backend.highlight_span) ->
          let token = String.sub source span.first (span.last - span.first) in
          if List.mem_assoc token expected || span.style = "string-2" then
            Some (token, span.style)
          else None) in
    check ("Clojure character highlighting in " ^ language ^ ": "
           ^ String.concat ", " (List.map (fun (token, style) -> token ^ "=" ^ style) styles))
      (styles = expected))
    ["Clojure", source; "ClojureScript", source; "Markdown", "```clojure\n" ^ source ^ "\n```"];
  print_endline "native Clojure character highlighting: OK"

let () =
  let module State = Codemirror_ml_state in
  let module Highlight = Native_code_highlight in
  let source = "// 😀 -> =>\nfn arrow() -> Range { match 0 { _ => 3 }; 1..2 }" in
  let state = State.Editor_state.create
      ~doc:(State.Change_set.String (State.Utf16.of_utf8 source))
      ~extensions:(Highlight.extension "Rust") () in
  let tree = Codemirror_ml_language.Language.syntax_tree state in
  let operators = Highlight.spans tree source
    |> Array.to_list
    |> List.filter_map (fun (span : Native_code_backend.highlight_span) ->
        if span.style = "operator" then Some (span.first, span.last) else None) in
  let first_line_break = String.index source '\n' in
  let return_arrow = String.index_from source first_line_break '-' in
  let match_arrow = String.index_from source return_arrow '=' in
  check "Rust return and match arrows receive operator ink"
    (operators = [return_arrow, return_arrow + 2; match_arrow, match_arrow + 2]);
  print_endline "native Rust arrow highlighting: OK"

let () =
  let module State = Codemirror_ml_state in
  let module Highlight = Native_code_highlight in
  let rust = {|// 😀 mut in a comment
pub fn bump(mut n: i32, out: &mut i32) {
    let mut total = n;
    let mut
        step = 1;
    let
        mut offset = 2;
    let mut (left, right) = (1, 2);
    let ptr: *mut i32 = out;
    let text = "mut";
    *out = total + step + offset + left + right;
}|} in
  let expected = ["comment"; "keyword"; "variable"; "variable"; "keyword";
                  "def"; "variable"; "def"; "variable"; "string"] in
  List.iter (fun (language, source) ->
    let state = State.Editor_state.create
        ~doc:(State.Change_set.String (State.Utf16.of_utf8 source))
        ~extensions:(Highlight.extension language) () in
    let tree = Codemirror_ml_language.Language.syntax_tree state in
    let styles = Highlight.spans tree source |> Array.to_list
      |> List.filter_map (fun (span : Native_code_backend.highlight_span) ->
          match String.sub source span.first (span.last - span.first) with
          | "mut" | "pub" | "// 😀 mut in a comment" | {|"mut"|} -> Some span.style
          | _ -> None) in
    check ("Rust mut foreground in " ^ language) (styles = expected))
    ["Rust", rust; "Markdown", "```rust\n" ^ rust ^ "\n```"];
  print_endline "native Rust mut highlighting: OK"

let () =
  let module State = Codemirror_ml_state in
  let module Highlight = Native_code_highlight in
  let rust = {|// 😀 "& | ^ %"
fn demo(mut x: u8, y: u8) -> u8 {
    let _borrowed = &x;
    let _bits = (x & y) | (x ^ (y % 3));
    let _logic = (x > 0 && y > 0) || x == y;
    x &= y; x |= y; x ^= y; x %= 3;
    x += 1;
    x
}|} in
  let expected = ["// 😀 \"& | ^ %\"", "comment"; "->", "operator";
                  "=", "operator"; "=", "operator"; "=", "operator";
                  ">", "operator"; ">", "operator"; "==", "operator";
                  "=", "operator"; "=", "operator"; "=", "operator"; "=", "operator";
                  "+=", "operator"] in
  List.iter (fun (language, source) ->
    let state = State.Editor_state.create
        ~doc:(State.Change_set.String (State.Utf16.of_utf8 source))
        ~extensions:(Highlight.extension language) () in
    let tree = Codemirror_ml_language.Language.syntax_tree state in
    let styles = Highlight.spans tree source |> Array.to_list
      |> List.filter_map (fun (span : Native_code_backend.highlight_span) ->
          match span.style with
          | "operator" | "comment" ->
              Some (String.sub source span.first (span.last - span.first), span.style)
          | _ -> None) in
    check ("Rust bitwise and remainder operator ink in " ^ language) (styles = expected))
    ["Rust", rust; "Markdown", "```rust\n" ^ rust ^ "\n```"];
  print_endline "native Rust operator highlighting: OK"

let () =
  let module State = Codemirror_ml_state in
  let module Highlight = Native_code_highlight in
  let rust = {|// 😀 ..= stays in this comment
fn count(n: usize) -> usize {
    let inclusive = 0..=n;
    let through = ..=n;
    let exclusive = 0..n;
    let text = "..=";
    let is_small = match n {
        0..=3 => true,
        _ => false,
    };
    inclusive.count() + (is_small as usize)
}|} in
  let expected =
    ["// 😀 ..= stays in this comment", "comment";
     "=", "operator"; "0", "number"; "=", "operator";
     "=", "operator"; "=", "operator";
     "=", "operator"; "0", "number";
     "=", "operator"; {|"..="|}, "string";
     "=", "operator"; "0", "number"; "=", "operator"; "3", "number";
     "=>", "operator"; "=>", "operator"] in
  List.iter (fun (language, source) ->
    let state = State.Editor_state.create
        ~doc:(State.Change_set.String (State.Utf16.of_utf8 source))
        ~extensions:(Highlight.extension language) () in
    let tree = Codemirror_ml_language.Language.syntax_tree state in
    let styles = Highlight.spans tree source |> Array.to_list
      |> List.filter_map (fun (span : Native_code_backend.highlight_span) ->
          let token = String.sub source span.first (span.last - span.first) in
          match token with
          | "=" | "=>" | "0" | "3" | "." | ".." | "..=" | {|"..="|}
          | "// 😀 ..= stays in this comment" -> Some (token, span.style)
          | _ -> None) in
    check ("Rust inclusive range foreground in " ^ language) (styles = expected))
    ["Rust", rust; "Markdown", "```rust\n" ^ rust ^ "\n```"];
  print_endline "native Rust inclusive range highlighting: OK"

let () =
  let module State = Codemirror_ml_state in
  let module Highlight = Native_code_highlight in
  let source =
    "#![doc = include_str!(\"README.md\")]\n\
     fn fail() -> ! { panic!(); }\n\
     fn main() {\n\
       println!(\"😀\"); std::format!(\"value\"); let items = vec![1];\n\
       println /* gap */ !(); Some!(); union!(); let value = !ready;\n\
       // println!\n\
     }" in
  let expected = ["never-type bang", "operator";
                  "println!", "variable-3"; "format!", "variable-3"; "vec!", "variable-3";
                  "println", "variable"; "/* gap */", "comment"; "!", "operator";
                  "Some", "builtin"; "!", "operator"; "union", "keyword";
                  "!", "operator"; "unary bang", "operator"; "// println!", "comment"] in
  List.iter (fun (language, source) ->
    let state = State.Editor_state.create
        ~doc:(State.Change_set.String (State.Utf16.of_utf8 source))
        ~extensions:(Highlight.extension language) () in
    let tree = Codemirror_ml_language.Language.syntax_tree state in
    let styles = Highlight.spans tree source
      |> Array.to_list
      |> List.filter_map (fun (span : Native_code_backend.highlight_span) ->
           let token = String.sub source span.first (span.last - span.first) in
           match token with
           | "!" when span.last < String.length source ->
               let token = match source.[span.last] with
                 | '(' -> "!"
                 | ' ' -> "never-type bang"
                 | 'r' -> "unary bang"
                 | _ -> "unexpected bang"
               in
               Some (token, span.style)
           | "include_str" | "include_str!" | "union!" -> Some (token, span.style)
           | _ when List.mem_assoc token expected -> Some (token, span.style)
           | _ -> None) in
    check ("Rust macro and bang operator ink in " ^ language) (styles = expected))
    ["Rust", source; "Markdown", "```rust\n" ^ source ^ "\n```"];
  print_endline "native Rust macro highlighting: OK"

let () =
  let module State = Codemirror_ml_state in
  let module Highlight = Native_code_highlight in
  let rust = "#[derive(Clone)]\nstruct Point { x: i32 }\nfn demo(xs: [Point; 1]) { xs[0].x; }" in
  let before = "// 😀\n" in
  List.iter (fun (language, prefix, suffix) ->
    let source = prefix ^ before ^ rust ^ suffix in
    let state = State.Editor_state.create
        ~doc:(State.Change_set.String (State.Utf16.of_utf8 source))
        ~extensions:(Highlight.extension language) () in
    let tree = Codemirror_ml_language.Language.syntax_tree state in
    let spans = Highlight.spans tree source |> Array.to_list in
    let attribute_end = String.index rust '\n' in
    String.iteri (fun index -> function
      | '(' | ')' | '[' | ']' | '{' | '}' ->
          let byte = String.length prefix + String.length before + index in
          let style = List.find_map (fun (span : Native_code_backend.highlight_span) ->
            if span.first <= byte && byte < span.last then Some span.style else None) spans in
          let expected = if index < attribute_end then Some "meta" else None in
          check (Printf.sprintf "Rust delimiter ink at byte %d in %s" byte language)
            (style = expected)
      | _ -> ()) rust)
    ["Rust", "", ""; "Markdown", "```rust\n", "\n```"];
  print_endline "native Rust delimiter highlighting: OK"

let () =
  let module State = Codemirror_ml_state in
  let module Highlight = Native_code_highlight in
  let rust = {|// 😀 Vec<T> is a generic type
#[doc = "Vec<T>"]
fn collect<T: Clone>(value: T) -> Vec<Option<T>> {
    let value = Option::<T>::Some(value);
    let text = "Vec<T>";
    let ch = '>';
    let shifted = (1 << 2) >> 1;
    let ok = 1 < 2 && 2 >= 1;
    vec![value]
}|} in
  List.iter (fun (language, source) ->
    let state = State.Editor_state.create
        ~doc:(State.Change_set.String (State.Utf16.of_utf8 source))
        ~extensions:(Highlight.extension language) () in
    let tree = Codemirror_ml_language.Language.syntax_tree state in
    let spans = Highlight.spans tree source in
    let ink_at byte =
      Array.find_map (fun (span : Native_code_backend.highlight_span) ->
        if span.first <= byte && byte < span.last then Some span.style else None) spans
    in
    let styles = ref [] in
    String.iteri (fun byte -> function
      | '<' | '>' -> styles := ink_at byte :: !styles
      | _ -> ()) source;
    let expected = List.map Option.some
        (["comment"; "comment"; "meta string"; "meta string"]
         @ List.init 9 (fun _ -> "operator")
         @ ["string"; "string"; "string-2"]
         @ List.init 6 (fun _ -> "operator")) in
    check ("Rust angle bracket ink in " ^ language) (List.rev !styles = expected))
    ["Rust", rust; "Markdown", "```rust\n" ^ rust ^ "\n```"];
  print_endline "native Rust generic angle highlighting: OK"

let () =
  let module State = Codemirror_ml_state in
  let module Highlight = Native_code_highlight in
  let rust = {|// 😀 'outer and 'static stay in the comment
fn pick<'a>(text: &'a str, fallback: &'static str) -> &'a str {
  let _: &'_ str = text;
  let quote = "'outer";
  let marker = 'x';
  'outer: loop {
    if text.starts_with(marker) { break 'outer; }
    if text.is_empty() { return fallback; }
    continue 'outer;
  }
  text
}|} in
  let expected = ["// 😀 'outer and 'static stay in the comment", "comment";
                  "a", "variable"; "a", "variable"; "static", "keyword";
                  "a", "variable"; "_", "variable"; {|"'outer"|}, "string";
                  "'x'", "string-2"; "outer", "variable"; "outer", "variable";
                  "outer", "variable"] in
  List.iter (fun (language, source) ->
    let state = State.Editor_state.create
        ~doc:(State.Change_set.String (State.Utf16.of_utf8 source))
        ~extensions:(Highlight.extension language) () in
    let tree = Codemirror_ml_language.Language.syntax_tree state in
    let styles = Highlight.spans tree source |> Array.to_list
      |> List.filter_map (fun (span : Native_code_backend.highlight_span) ->
          let token = String.sub source span.first (span.last - span.first) in
          match span.style with
          | "comment" | "string" | "string-2" -> Some (token, span.style)
          | _ when source.[span.first] = '\''
                || (span.first > 0 && source.[span.first - 1] = '\'') ->
              Some (token, span.style)
          | _ -> None) in
    check ("Rust lifetime and loop label ink in " ^ language) (styles = expected))
    ["Rust", rust; "Markdown", "```rust\n" ^ rust ^ "\n```"];
  print_endline "native Rust lifetime and loop label highlighting: OK"

let () =
  let module State = Codemirror_ml_state in
  let module Highlight = Native_code_highlight in
  let source = {|// 😀 'x' stays in the comment
fn demo<'a>(text: &'a str) {
  let chars = ['x', '♥', '\t', '\u{002764}', b'x', b'\\', b'\x41'];
  let legacy = ['🦀', '\u{2764}', '\\'];
  let string = "'x'";
}|} in
  let expected =
    ["// 😀 'x' stays in the comment", "comment";
     "'x'", "string-2"; "'♥'", "string-2"; {|'\t'|}, "string-2";
     {|'\u{002764}'|}, "string-2"; "b'x'", "string-2"; {|b'\\'|}, "string-2";
     {|b'\x41'|}, "string-2"; "'🦀'", "string"; {|'\u{2764}'|}, "string";
     {|'\\'|}, "string"; {|"'x'"|}, "string"] in
  List.iter (fun (language, source) ->
    let state = State.Editor_state.create
        ~doc:(State.Change_set.String (State.Utf16.of_utf8 source))
        ~extensions:(Highlight.extension language) () in
    let tree = Codemirror_ml_language.Language.syntax_tree state in
    let styles = Highlight.spans tree source |> Array.to_list
      |> List.filter_map (fun (span : Native_code_backend.highlight_span) ->
          match span.style with
          | "string" | "string-2" | "comment" ->
              Some (String.sub source span.first (span.last - span.first), span.style)
          | _ -> None) in
    check ("Rust character literal ink in " ^ language) (styles = expected))
    ["Rust", source; "Markdown", "```rust\n" ^ source ^ "\n```"];
  print_endline "native Rust character highlighting: OK"

let () =
  let module State = Codemirror_ml_state in
  let module Highlight = Native_code_highlight in
  let source =
    "// 😀\n\
     struct Point { field: i32, Option: i32, Some: i32, union: i32 }\n\
     fn demo() {\n\
       let point = Point { field: 1, Option: 2, Some: 3, union: 4 };\n\
       let Point { field: bound, .. } = point;\n\
       point.field; point.Option; point.Some; point.union; point.draw();\n\
     }" in
  let fields = ["field", "variable"; "Option", "atom"; "Some", "builtin"; "union", "keyword"] in
  let expected = fields @ fields @ ["field", "variable"] @ fields @ ["draw", "variable"] in
  List.iter (fun (language, source) ->
    let state = State.Editor_state.create
        ~doc:(State.Change_set.String (State.Utf16.of_utf8 source))
        ~extensions:(Highlight.extension language) () in
    let tree = Codemirror_ml_language.Language.syntax_tree state in
    let styles = Highlight.spans tree source
      |> Array.to_list
      |> List.filter_map (fun (span : Native_code_backend.highlight_span) ->
          let token = String.sub source span.first (span.last - span.first) in
          if List.mem_assoc token expected then Some (token, span.style) else None) in
    check ("Rust field and method ink in " ^ language ^ ": "
           ^ String.concat ", " (List.map (fun (name, style) -> name ^ "=" ^ style) styles))
      (styles = expected))
    ["Rust", source; "Markdown", "```rust\n" ^ source ^ "\n```"];
  print_endline "native Rust field highlighting: OK"

let () =
  let module State = Codemirror_ml_state in
  let module Highlight = Native_code_highlight in
  let source = {|// 😀 std::collections
use std::collections::HashMap;
use support::{nested::Item as Alias, io::*, union::Value};
use core::option::Option::Some;
fn demo() {
  let value = std::collections::HashMap::new();
  let literal = "std::collections";
}|} in
  let path = ["std", "variable"; "collections", "variable"; "HashMap", "variable"] in
  let expected =
    ["// 😀 std::collections", "comment"] @ path
    @ ["support", "variable"; "nested", "variable"; "Item", "variable";
       "Alias", "variable"; "io", "variable"; "union", "keyword"; "Value", "variable";
       "core", "variable"; "option", "variable";
       "Option", "atom"; "Some", "builtin"]
    @ path @ ["\"std::collections\"", "string"] in
  List.iter (fun (language, source) ->
    let state = State.Editor_state.create
        ~doc:(State.Change_set.String (State.Utf16.of_utf8 source))
        ~extensions:(Highlight.extension language) () in
    let tree = Codemirror_ml_language.Language.syntax_tree state in
    let styles = Highlight.spans tree source
      |> Array.to_list
      |> List.filter_map (fun (span : Native_code_backend.highlight_span) ->
          let token = String.sub source span.first (span.last - span.first) in
          if List.mem_assoc token expected then Some (token, span.style) else None) in
    check ("Rust path highlighting in " ^ language ^ ": "
           ^ String.concat ", " (List.map (fun (token, style) -> token ^ "=" ^ style) styles))
      (styles = expected))
    ["Rust", source; "Markdown", "```rust\n" ^ source ^ "\n```"];
  print_endline "native Rust path highlighting: OK"

let () =
  let module State = Codemirror_ml_state in
  let module Highlight = Native_code_highlight in
  let source =
    "(* 😀 ~path ?mode *)\n\
     let open_file ~path ?mode () = path, mode\n\
     let config = open_file ~path:\"?mode\" ?mode:requested_mode ()" in
  let expected = ["(* 😀 ~path ?mode *)", "comment"; "~path", "variable-2";
                  "?mode", "variable-2"; "path", "variable"; "mode", "variable";
                  "~path", "variable-2"; "\"?mode\"", "string"; "?mode", "variable-2"] in
  List.iter (fun (language, source) ->
    let state = State.Editor_state.create
        ~doc:(State.Change_set.String (State.Utf16.of_utf8 source))
        ~extensions:(Highlight.extension language) () in
    let tree = Codemirror_ml_language.Language.syntax_tree state in
    let styles = Highlight.spans tree source
      |> Array.to_list
      |> List.filter_map (fun (span : Native_code_backend.highlight_span) ->
          let token = String.sub source span.first (span.last - span.first) in
          if List.mem_assoc token expected || span.style = "variable-2" then
            Some (token, span.style)
          else None) in
    check ("OCaml label highlighting in " ^ language) (styles = expected))
    ["OCaml", source; "Markdown", "```ocaml\n" ^ source ^ "\n```"];
  print_endline "native OCaml label highlighting: OK"

let () = with_test_entry (fun () ->
  let module W = Lui_window in
  let store = Lui_store.create () in
  let ui = W.Ui.create () and rects = W.Rects.create () in
  let engine =
    Text_engine.create ~scene:(fun () -> failwith "Unexpected paint")
      ~scale:(fun () -> 1.) ~store:(fun () -> store)
  in
  Text_engine.bind_input engine ui;
  let backend = { backend_profile = profile LinuxOS GenericHost
                ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) } in
  let registry = Lui_extension.registry () in
  Logseq_codemirror.register registry;
  let source = "{\n  \"café 😀\": {\n    \"value\": 1\n  }\n}" in
  let app = Lui_app.create_with_extensions backend registry ("JSON", source)
      (fun _ next -> next)
      (fun _ model _ ->
        let open Lui_elements in
        row [reactive (fun (lang, value) ->
          Logseq_codemirror.cm ~uuid:"fold-boundary" ~lang
            ~value ~source_role:"block" ()) model]) in
  let connect () =
    Logseq_codemirror.connect_mounted ~application:(Lui_app.runtime app) ui store
      ~window_focused:(fun () -> true) ~with_entry:(fun run -> run ())
  in
  Fun.protect ~finally:(fun () ->
    Logseq_codemirror.dispose_mounted ();
    ignore (Lui_app.dispose app)) (fun () ->
    ignore (Lui_app.start app);
    ignore (Lui_app.flush app);
    connect ();
    let node = List.find (fun id -> Lui_store.kind store id = "textarea")
        (Lui_store.preorder store) in
    W.Ui.set_focused ui store node;
    let key key mods = ignore (W.Ui.handle ui store rects (W.Input.Key_down (key, mods, false))) in
    let plain = W.Input.mods_none in
    let fold () = key (W.Input.Other 47) { plain with ctrl = true; shift = true } in
    key W.Input.Home plain;
    fold ();
    let folded = Option.get (Logseq_codemirror.folding ~node source) in
    check "Native JSON fold hides the multiline value"
      (Native_code_folding.text folded = "{…}");
    let last = String.length source in
    key W.Input.End plain;
    key W.Input.Arrow_left { plain with meta = true; shift = true };
    check "Shift-Cmd-Left selects the whole projected line"
      (W.Ui.caret ui = 0 && W.Ui.sel_anchor ui = last);
    key W.Input.Home plain;
    key W.Input.Arrow_right { plain with ctrl = true; shift = true };
    check "Shift-Ctrl-Right selects the whole projected line"
      (W.Ui.caret ui = last && W.Ui.sel_anchor ui = 0);
    key W.Input.Home plain;
    (* Delete at the leading edge of the placeholder. *)
    key W.Input.Arrow_right plain;
    let caret = W.Ui.caret ui in
    key W.Input.Delete plain;
    check "Deleting toward a native fold reveals the hidden text"
      (caret = 1 && W.Ui.caret ui = caret && W.Ui.shadow ui = source
       && Logseq_codemirror.folding ~node source = None);
    fold ();
    key W.Input.Arrow_right plain;
    let caret = W.Ui.caret ui in
    key W.Input.Backspace plain;
    check "Backspace after crossing a native fold reveals the hidden text"
      (caret = last - 1 && W.Ui.caret ui = caret && W.Ui.shadow ui = source
       && Logseq_codemirror.folding ~node source = None);
    ignore (W.Ui.set_selection ui store node ~anchor:2 ~caret:2);
    fold ();
    ignore (W.Ui.set_selection ui store node ~anchor:0 ~caret:0);
    fold ();
    let refresh ?(lang = "JSON") value =
      ignore (Lui_app.send app (lang, value));
      ignore (Lui_app.flush app);
      connect ()
    in
    let refreshed = "\n" ^ source in
    refresh refreshed;
    let shown value = Option.map Native_code_folding.text
        (Logseq_codemirror.folding ~node value) in
    check "An external edit outside a native fold remaps its placeholder"
      (shown refreshed = Some "\n{…}");
    Logseq_codemirror.unfold_placeholder ~node ~first:2;
    check "Unfolding the outer range preserves the remapped inner fold"
      (shown refreshed = Some "\n{\n  \"café 😀\": {…}\n}");
    let outside = "\n{\n  \"café 😁\": {\n    \"value\": 1\n  }\n}\n" in
    refresh outside;
    check "Disjoint external edits preserve the fold between them"
      (shown outside = Some "\n{\n  \"café 😁\": {…}\n}\n");
    let changed = "\n\n{\n  \"café 😁\": {\n    \"value\": 2\n  }\n}\n" in
    refresh changed;
    check "An external edit inside a native fold reveals the updated source"
      (shown changed = None && W.Ui.shadow ui = changed);
    let python_source = "value = \"\"\"a\nb\n\"\"\"" in
    refresh ~lang:"Python" python_source;
    ignore (W.Ui.set_selection ui store node ~anchor:0 ~caret:0);
    fold ();
    check "Python folds the multiline string" (shown python_source = Some "value = \"\"\"a…");
    let changed_visible = "value = \"\"\"c\nb\n\"\"\"" in
    refresh ~lang:"Python" changed_visible;
    check "Editing up to a fold boundary preserves valid Python folds"
      (shown changed_visible = Some "value = \"\"\"c…"));
  print_endline "native code-fold deletion boundary: OK")

let () = with_test_entry (fun () ->
  let store = Lui_store.create () and errors = ref [] in
  let expect message condition = if not condition then errors := message :: !errors in
  let backend = { backend_profile = profile LinuxOS GenericHost
                ; apply_batch = (fun batch -> Lui_store.apply_batch store batch; true) } in
  let registry = Lui_extension.registry () in
  Logseq_el.register_all registry;
  Logseq_katex.register registry;
  Logseq_codemirror.register registry;
  Logseq_editor.register registry;
  let uuid = "calc-live" in
  let app = Lui_app.create_with_extensions backend registry Model.initial
      (fun model _ -> model)
      (fun context _ _ ->
         Editor_state.ensure context;
         Render.code_block ~self:uuid "calc" "1+1") in
  Fun.protect ~finally:(fun () ->
    Outliner_ops.cancel_pending_save ();
    ignore (Lui_app.dispose app)) (fun () ->
    ignore (Lui_app.start app);
    ignore (Lui_app.flush app);
    let has text =
      List.exists (fun id -> Lui_store.string_prop store id "text" = Some text)
        (Lui_store.preorder store)
    in
    expect "Initial calc results did not render" (has "2");
    let textarea =
      List.find_opt
        (fun id ->
          Lui_store.kind store id = "textarea"
          && Lui_store.string_prop store id "accessibility-identifier"
             = Some ("edit-block-" ^ uuid))
        (Lui_store.preorder store)
    in
    expect "Native calc block did not mount a textarea editing surface"
      (textarea <> None);
    (match textarea with
     | Some textarea ->
         ignore
           (Lui_app.dispatch_event app
              (TextChanged (textarea, "1+1\n2+3")));
         ignore (Lui_app.flush app)
     | None -> ());
    expect "Editing the calc textarea did not refresh native results" (has "5");
    List.iter prerr_endline (List.rev !errors);
    check "Native live calc results" (!errors = []));
  print_endline "native live calc results: OK")

let () = with_test_entry (fun () ->
  let module S = Editor_state in
  check "The native fixture must declare its caret painter" (Ui_services.env_paints_caret ());
  let previous_sink = !Editor_sink.current and previous_frame = !S.active_frame
  and previous_focus = !S.pending_focus in
  Fun.protect ~finally:(fun () ->
    Editor_sink.current := previous_sink;
    S.active_frame := previous_frame;
    S.pending_focus := previous_focus) (fun () ->
    S.pending_focus := None;
    let scheduler = Signal.scheduler () in
    let uuid = "host-painted-caret" in
    let editing = S.mk_editing ~uuid ~buffer:"text" ~scope:"main" ~base:"text" () in
    let caret = {Edit_input.x=8; y=0; w=0; h=18} in
    let selection = {caret with Edit_input.w=12} in
    let overlay = {Edit_input.caret=Some caret; selection=[selection]} in
    let frame = Signal.state scheduler overlay in
    S.active_frame := Some frame;
    S.st := Some (Signal.state scheduler {S.initial with editing=Some editing});
    let measurements = ref 0 in
    let conduit = {Edit_input.no_conduit with
      caret_rect=(fun ?upstream:_ _ -> incr measurements; Some caret);
      selection_rects=(fun _ -> incr measurements; [selection])} in
    Editor_sink.current := {Editor_sink.no_impl with
      conduit=(fun _ -> Some conduit)};
    Editor_actions.update_model uuid Fun.id;
    check "A read-only editor event scheduled a model update"
      (Signal.state_pending (S.state ()) = None);
    check "The host-painted collapsed caret still needs a shared overlay"
      (Editor_actions.refresh_overlay ~frame ~flush:false uuid
       && !measurements=0 && Signal.state_pending frame=Some Edit_input.empty_frame);
    let model = Edit_model.select editing.model ~anchor:0 ~focus:2 in
    S.set_silent (fun state -> {state with editing=Some (S.with_model editing model)});
    check "The native caret optimization must still measure text selection"
      (Editor_actions.refresh_overlay ~frame ~flush:false uuid
       && !measurements=2 && Signal.state_pending frame=Some overlay));
  print_endline "native caret-only input skips shared overlay measurements: OK")

let () = with_test_entry (fun () ->
  let module S = Editor_state in
  let previous_sink = !Editor_sink.current and previous_state = !S.st in
  Fun.protect ~finally:(fun () ->
    Editor_sink.current := previous_sink;
    S.st := previous_state;
    Outliner_ops.cancel_pending_save ()) (fun () ->
    let scheduler = Signal.scheduler () in
    let owner =
      object
        method changed (_ : string) = ()
        method submit (_ : string) = ()
        method dismiss = ()
        method current = true
        method asset_target = ""
      end
    in
    let install uuid source conduit =
      let editing =
        S.mk_editing ~uuid ~buffer:source ~scope:"main" ~base:source
          ~caret:(String.length source) ~owner:(S.Explicit_draft owner) ()
      in
      S.st := Some (Signal.state scheduler {S.initial with editing=Some editing});
      Editor_sink.current := {Editor_sink.no_impl with
        conduit=(fun _ -> Some conduit)}
    in
    let uuid = "cold-vertical-order" in
    let source = String.make 16 'a' in
    let line_calls = ref 0 in
    let line_ranges () =
      incr line_calls;
      if !line_calls = 1 then [] else [0, 8; 8, 16]
    in
    let caret_rect ?upstream:_ off =
      if off = 0 then Some {Edit_input.x=0; y=0; w=0; h=10}
      else if off = String.length source then
        Some {Edit_input.x=80; y=10; w=0; h=10}
      else None
    in
    let conduit =
      { Edit_input.no_conduit with
        caret_rect
      ; line_ranges
      ; async_measurement=true
      ; offset_at=(fun ~x:_ ~y -> if y < 10 then Some 12 else None)
      }
    in
    install uuid source conduit;
    Editor_keys.apply_input uuid
      (Edit_input.Key (Edit_model.key_ev "ArrowUp", false));
    Editor_keys.apply_input uuid (Edit_input.Insert "R");
    Editor_keys.apply_input uuid Edit_input.Focus;
    check "Input behind cold vertical geometry is held across focus lifecycle"
      ((Option.get (S.editing ())).S.buffer = source);
    for _ = 1 to 5 do
      Unix.sleepf 0.02;
      Host.drain ()
    done;
    let expected = String.sub source 0 12 ^ "R" ^ String.sub source 12 4 in
    check "Cold soft-wrap geometry replays input at the moved caret"
      ((Option.get (S.editing ())).S.buffer = expected);
    let uuid = "cold-home-order" in
    line_calls := 0;
    install uuid source conduit;
    Editor_keys.apply_input uuid (Edit_input.Key (Edit_model.key_ev "Home", false));
    Editor_keys.apply_input uuid (Edit_input.Insert "R");
    for _ = 1 to 5 do
      Unix.sleepf 0.02;
      Host.drain ()
    done;
    let expected = String.sub source 0 8 ^ "R" ^ String.sub source 8 8 in
    check "Home waits for the visual row before inserting text"
      ((Option.get (S.editing ())).S.buffer = expected);
    let click_uuid = "cold-vertical-click" in
    let click_source = "aaaa\nbbbb" in
    let caret_calls = ref 0 in
    let caret_rect ?upstream:_ off =
      incr caret_calls;
      if !caret_calls = 1 then None
      else if off = 0 then Some {Edit_input.x=0; y=0; w=0; h=10}
      else if off = String.length click_source then
        Some {Edit_input.x=40; y=10; w=0; h=10}
      else None
    in
    let click_conduit =
      { Edit_input.no_conduit with
        caret_rect
      ; line_ranges=(fun () -> [0, 4; 5, 9])
      ; async_measurement=true
      ; offset_at=(fun ~x:_ ~y:_ -> Some 6)
      }
    in
    install click_uuid click_source click_conduit;
    Editor_keys.apply_input click_uuid
      (Edit_input.Key (Edit_model.key_ev "ArrowUp", false));
    Editor_keys.apply_input click_uuid (Edit_input.Insert "Q");
    check "Input behind a pending vertical move is held before a click"
      ((Option.get (S.editing ())).S.buffer = click_source);
    Editor_keys.apply_input click_uuid
      (Edit_input.Pointer { offset = 1; extend = false; upstream = false });
    Editor_keys.apply_input click_uuid (Edit_input.Insert "Z");
    for _ = 1 to 5 do
      Unix.sleepf 0.02;
      Host.drain ()
    done;
    let after_q = click_source ^ "Q" in
    let click_expected =
      String.sub after_q 0 1 ^ "Z"
      ^ String.sub after_q 1 (String.length after_q - 1)
    in
    check "A click cancels a pending vertical move without losing ordered input"
      ((Option.get (S.editing ())).S.buffer = click_expected));
  print_endline "native cold vertical geometry input ordering: OK")

let () = with_test_entry (fun () ->
  let module S = Editor_state in
  let module W = Wire in
  let previous = Model.empty_block ~uuid:"preceding" ~title:"Previous café" ~is_page:false in
  let removed uuid = Model.empty_block ~uuid ~title:"Selected" ~is_page:false in
  let page = Option.get (Decode.page_of_summary (W.Map
    [W.kw "block/uuid", W.Uuid "deletion-page";
     W.kw "block/title", W.String "Deletion fixture"])) in
  let page = { page with Model.page_blocks =
    [previous; removed "selected-a"; removed "selected-b"] } in
  let model = ref { Model.initial with repo = Some "deletion-fixture";
    route = Model.Page "deletion-page"; route_page = Some page } in
  let old_model = !Runtime.read_model and old_worker = !Runtime.worker
  and old_send = !Runtime.app_send and old_flush = !Runtime.app_flush
  and old_page = !Runtime.current_page and old_generation = !Runtime.load_gen in
  Fun.protect ~finally:(fun () ->
    Editor_actions.cancel_pending_focus ();
    Runtime.read_model := old_model; Runtime.worker := old_worker;
    Runtime.app_send := old_send; Runtime.app_flush := old_flush;
    Runtime.current_page := old_page; Runtime.load_gen := old_generation)
    (fun () ->
      let scheduler = Signal.scheduler () in
      S.st := Some (Signal.state scheduler S.initial);
      Runtime.read_model := (fun () -> !model);
      Runtime.app_send := (fun action -> model := Update.apply !model action; true);
      Runtime.app_flush := (fun () -> Signal.stabilize scheduler);
      Runtime.worker := Some {
        Worker_client.invoke_fn = (fun name _ ->
          Js.Promise.resolve (match name with
            | "thread-api/apply-outliner-ops" | "thread-api/get-case-page"
            | "thread-api/get-page-route-info" -> W.Nil
            | "thread-api/get-page-blocks-tree" ->
                W.Array [W.Map [W.kw "block/uuid", W.Uuid "preceding";
                                W.kw "block/title", W.String previous.block_title]]
            | "thread-api/get-render-snapshots" -> W.Map []
            | _ -> failwith ("Unexpected selection deletion request: " ^ name)));
        on_message = (fun _ _ -> ());
        dead = Js.Promise.make (fun ~resolve:_ ~reject:_ -> ()) };
      S.set (fun st -> { st with selected = S.String_set.of_list ["selected-a"; "selected-b"];
        anchor = Some "selected-b" });
      Signal.stabilize scheduler;
      Editor_actions.delete_selection ();
      Host.drain ();
      check "The selected range was removed" (List.map (fun block -> block.Model.block_uuid)
        (Option.get (!model).Model.route_page).Model.page_blocks = [Some "preceding"]);
      check "Deleting the selection opens the previous block at its end"
        (match S.editing () with
         | Some e -> e.uuid = "preceding" && e.scope = "main"
                     && e.model.Edit_model.caret = String.length previous.block_title
                     && S.String_set.is_empty (S.selected ())
         | None -> false)))

let () = with_test_entry (fun () ->
  let store = Lui_store.create () in
  let backend = {backend_profile=profile MacOS GenericHost;
    apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
  let previous = !Cards_state.st_ref in
  Cards_state.st_ref := None;
  let app = Lui_app.create backend Model.initial (fun m () -> m)
    (fun _ model _ -> Cards_view.cards_body (Cards_state.init model)) in
  Fun.protect ~finally:(fun () ->
    ignore (Lui_app.dispose app); Cards_state.st_ref := previous) (fun () ->
    ignore (Lui_app.start app);
    let cards = Option.get !Cards_state.st_ref in
    let layout = Lui_layout.create () in
    let find () =
      ignore (Lui_app.flush app);
      List.find_opt (fun id -> Lui_store.string_prop store id "accessibility-identifier"
        = Some "card-practice-again") (Lui_store.preorder store) in
    check "Empty decks have no retry action" (find () = None);
    Signal.set cards.all_cards [1];
    List.iter (fun finished ->
      if finished then begin Signal.set cards.cards [1]; Signal.set cards.pos 1 end;
      let again = Option.get (find ()) in
      check "Practice again uses neutral outline styling"
        (Lui_store.string_prop store again "variant" = Some "outline"
         && Lui_store.string_prop store again "hover-background" = Some "var(--lx-gray-02, var(--rx-gray-02))");
      List.iter (fun width ->
        Lui_layout.sync ~width ~height:800.
          ~measure:(fun _ value _ _ -> Some (float (String.length value) *. 7.,20.)) layout store;
        let button = Option.get (Lui_layout.rect layout again) in
        check "Practice again stays left-aligned and content-sized in both review states"
          (button.x = 8. && button.h = 28. && button.w > 40. && button.w < 240.))
        [480.;980.]) [false;true];
    print_endline "native practice again layout: OK"))

let () = with_test_entry (fun () ->
  let module W = Wire in
  let check_cell ~ident ~ty ~value ~public ~editable =
    let store = Lui_store.create () in
    let backend = {backend_profile=profile MacOS GenericHost;
      apply_batch=(fun batch -> Lui_store.apply_batch store batch; true)} in
    let property = W.Map ([W.Keyword "db/ident", W.Keyword ident;
                           W.Keyword "logseq.property/type", W.Keyword ty]
      @ match public with
        | None -> []
        | Some flag -> [W.Keyword "logseq.property/built-in?", W.Bool true;
                        W.Keyword "logseq.property/public?", W.Bool flag]) in
    let column = Option.get (Views_table.column_of_property property) in
    let registry = Lui_extension.registry () in
    Logseq_el.register_all registry;
    Logseq_katex.register registry; Logseq_codemirror.register registry; Logseq_editor.register registry;
    let app = Lui_app.create_with_extensions backend registry () (fun () () -> ())
      (fun ctx _ _ ->
        let inst = Views_state.make ~sched:ctx.Lui_ui.ui_scheduler
          ~kind:Views_state.KAllPages ~feature:"asset-table" ~owner:W.Nil in
        Views_table.cell_content inst ~row_uuid:"asset-row" ~blk:(W.Map [W.Keyword ident,value]) column) in
    Fun.protect ~finally:(fun () -> ignore (Lui_app.dispose app)) (fun () ->
      ignore (Lui_app.start app); ignore (Lui_app.flush app);
      let nodes = Lui_store.preorder store in
      let interactive = List.exists (fun id ->
        Lui_store.bool_prop store id "press-enabled" || Lui_store.kind store id = "input") nodes in
      check ("Cell editability for " ^ ident) (interactive = editable);
      check ("Table cell keeps the value of " ^ ident)
        (List.exists (fun id -> Lui_store.string_prop store id "text" = Some (Views_wire.prop_text value)) nodes))
  in
  check_cell ~ident:"logseq.property.asset/type" ~ty:"string" ~value:(W.String "png")
    ~public:(Some false) ~editable:false;
  check_cell ~ident:"logseq.property.asset/width" ~ty:"raw-number" ~value:(W.Int 720)
    ~public:(Some false) ~editable:false;
  check_cell ~ident:"logseq.property.asset/external-url" ~ty:"string" ~value:(W.String "example")
    ~public:(Some true) ~editable:true;
  check_cell ~ident:"user.property/Type" ~ty:"string" ~value:(W.String "png")
    ~public:None ~editable:true;
  print_endline "native table property editability: OK")
