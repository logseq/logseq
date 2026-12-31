(* Unit tests for the shared editor view + input layer:

   - run-node emit structure: line rows, plain/delim/pill runs, the
     zero-width pad, the logseq-editor sink node and its props
   - shape-gated rebuild: typing inside a Plain run republishes only
     the changed ~value prop (node ids stay); delimiter reveal flips
     only the style-class prop
   - input-event -> model mapping incl. composition commit/cancel and
     routed intents (split/merge/indent/outdent via the route record)
   - U16 unit mode: stepping over proper JS strings (the web surface) *)

open Test_check
open Lui_protocol
module M = Edit_model
module E = Edit_input
module DM = Drive.Model
module S = Drive.Session

(* ---------- harness ---------- *)

(* per-runtime plumbing: the web entry supplies Stub_dom and the web
   extension registrations; the native entry supplies a no-op install
   and the native registry set. The scenario bodies below are
   identical in both runtimes. *)
type env =
  { install : unit -> unit
  ; register_extensions : Lui_extension.extension_registry -> unit
  ; utf16 : bool
      (* the runtime's string semantics: JS strings measure UTF-16
         code units; native strings measure UTF-8 bytes *)
  }

type tmodel =
  { ed : M.t
  ; frame : E.frame
  }

type tact =
  | In of E.event
  | Frame of E.frame

type harness =
  { s : (tmodel, tact) S.t
  ; routed : string list ref (* routed intents, most recent first *)
  ; conduit : E.conduit ref
  }

let route_of routed =
  { E.split_block = (fun () -> routed := "split" :: !routed)
  ; merge_prev = (fun () -> routed := "merge" :: !routed)
  ; indent = (fun () -> routed := "indent" :: !routed)
  ; outdent = (fun () -> routed := "outdent" :: !routed)
  ; cancel = (fun () -> routed := "cancel" :: !routed)
  ; focused = (fun b -> routed := (if b then "focus" else "blur") :: !routed)
  ; menu = (fun n -> routed := ("menu:" ^ n) :: !routed)
  }

let mount_editor ~env ?(units = M.Bytes) source =
  env.install ();
  let routed = ref [] in
  let conduit = ref E.no_conduit in
  let route = route_of routed in
  let reducer (m : tmodel) (a : tact) : tmodel =
    match a with
    | Frame f -> { m with frame = f }
    | In ev -> { m with ed = E.handle ~route ~conduit:!conduit m.ed ev }
  in
  let registry = Lui_extension.registry () in
  env.register_extensions registry;
  let view _ctx ms send =
    let ed_s = Signal.map (fun m -> m.ed) ms in
    let frame_s = Signal.map (fun m -> m.frame) ms in
    Edit_view.view ~model:ed_s ~frame:frame_s ~block_id:"b1"
      ~on_input:(fun ev -> ignore (send (In ev))) ~cls:""
  in
  let s =
    S.mount ~registry ~profile:Logseq_editor.web_profile
      ~initial:{ ed = M.create ~units source; frame = E.empty_frame }
      ~reducer ~view ()
  in
  { s; routed; conduit }

let send h a =
  ignore (Lui_app.send h.s.S.app a);
  S.poll h.s

let ed h = (S.read_model h.s).ed
let tree h = h.s.S.tree

let sel str =
  match DM.selector_of_string str with
  | Some x -> x
  | None -> failwith ("bad selector " ^ str)

(* nodes whose style-class prop contains [needle] *)
let cls_nodes h needle =
  List.filter
    (fun (n : DM.node) ->
      match DM.string_prop n "style-class" with
      | Some s -> DM.contains_ic s needle
      | None -> false)
    (DM.all_nodes (tree h))

let cls_ids h needle = List.map (fun (n : DM.node) -> n.DM.id) (cls_nodes h needle)

let sink_node h =
  match DM.first (tree h) (sel "ext:logseq-editor") with
  | Some n -> n
  | None ->
      failwith ("no logseq-editor node; tree:\n" ^ DM.dump (tree h))

let fields kvs =
  List.fold_left
    (fun m (k, v) -> String_map.add k v m)
    String_map.empty kvs

let ext_event h name kvs =
  S.extension_event h.s ~node:(sink_node h).DM.id
    ~identifier:"logseq-editor" ~name ~fields:(fields kvs)

(* ---------- emit structure ---------- *)

let test_emit_structure ~env () =
  let h = mount_editor ~env "a **b** and [[Page]] tail" in
  let t = tree h in
  (* .block-editor column: line row + overlay + extension sink *)
  let editor =
    match DM.first t (sel "prop:style-class=block-editor") with
    | Some n -> n
    | None -> failwith ("no .block-editor; tree:\n" ^ DM.dump t)
  in
  let kids = DM.children t editor.DM.id in
  eqi "block-editor children" 3 (List.length kids);
  (match List.nth_opt kids 0 with
   | Some line ->
       check "first child is ed-line"
         (DM.string_prop line "style-class" = Some "ed-line");
       (* run texts in order: "a " | "**" | "b" | "**" | " and " |
          pill("Page") | " tail" | pad *)
       let texts = DM.children t line.DM.id in
       eqi "frag count" 8 (List.length texts);
       let vals =
         List.map
           (fun n -> Option.value (DM.string_prop n "text") ~default:"?")
           texts
       in
       eqs "frag values" "a ;**;b;**; and ;[[Page]]; tail"
         (String.concat ";" (List.filteri (fun i _ -> i < 7) vals));
       (* pad is a single U+200B: one UTF-16 code unit on the web
          surface, its three-byte UTF-8 encoding at native *)
       eqi "pad is ZWSP"
         (if env.utf16 then 1 else 3)
         (String.length (List.nth vals 7));
       (* classes: plain carries no extra, delims hidden at caret 0,
          page title editable, pad last *)
       let clss =
         List.map
           (fun n -> Option.value (DM.string_prop n "style-class")
                       ~default:"")
           texts
       in
       check "frag classes"
         (List.nth clss 0 = "ed-r"
          && DM.contains_ic (List.nth clss 1) "ed-hidden"
          && DM.contains_ic (List.nth clss 2) "ed-bold"
          && DM.contains_ic (List.nth clss 3) "ed-hidden"
          && List.nth clss 4 = "ed-r"
          && DM.contains_ic (List.nth clss 5) "ed-raw"
          && List.nth clss 6 = "ed-r"
          && DM.contains_ic (List.nth clss 7) "ed-pad")
   | None -> check "first child is ed-line" false);
  (* overlay mounts but shows no caret until a frame arrives *)
  check "overlay mounted"
    (Option.is_some (DM.first t (sel "prop:style-class=ed-overlay")));
  check "no caret bar before measurement" (cls_nodes h "ed-caret" = []);
  (* sink node carries identity + measurement props *)
  let sink = sink_node h in
  check "sink block-id"
    (DM.prop t sink.DM.id "block-id" = Some (StringValue "b1"));
  check "sink caret prop"
    (DM.prop t sink.DM.id "caret" = Some (IntValue 0));
  (* runs prop zips frags: 7 source frags + pad *)
  (match DM.string_prop sink "runs" with
   | Some runs ->
       eqi "runs entries" 8
         (List.length (String.split_on_char ';' runs))
   | None -> check "runs prop" false)

let test_empty_line_pad ~env () =
  let h = mount_editor ~env "" in
  let pads = cls_ids h "ed-pad" in
  eqi "pad on empty buffer" 1 (List.length pads);
  check "empty caret span" (DM.string_prop (sink_node h) "runs" = Some "0,0,z");
  send h (In (E.Insert "x"));
  let line = List.hd (cls_nodes h "ed-line") in
  let children = DM.children (tree h) line.DM.id in
  check "Typing keeps the same pad after the text"
    (match children with
     | [run; pad] -> DM.string_prop run "text" = Some "x" && pads = [pad.DM.id]
     | _ -> false);
  check "The sink spans match the text and the pad"
    (DM.string_prop (sink_node h) "runs" = Some "0,1,p;1,1,z");
  send h (In (E.Insert "\ny"));
  eqi "A newline mounts a second line" 2 (List.length (cls_nodes h "ed-line"));
  check "Adding a line keeps the first line and pad"
    (List.mem line.DM.id (cls_ids h "ed-line")
     && List.for_all (fun id -> List.mem id (cls_ids h "ed-pad")) pads);
  check "The sink includes each line's caret pad in document order"
    (DM.string_prop (sink_node h) "runs" = Some "0,1,p;1,1,z;2,3,p;3,3,z")

(* ---------- shape-gated rebuild ---------- *)

let test_shape_gated ~env () =
  let h = mount_editor ~env "a **b** c" in
  let ids0 = List.sort compare (cls_ids h "ed-r") in
  let count0 = DM.node_count (tree h) in
  (* caret into the first plain run, then type *)
  send h (In (E.Pointer { offset = 1; extend = false; upstream = false }));
  send h (In (E.Insert "x"));
  let ids1 = List.sort compare (cls_ids h "ed-r") in
  eqi "node count stable on inner edit" count0
    (DM.node_count (tree h));
  check "frag ids stable on inner edit" (ids0 = ids1);
  eqs "source updated" "ax **b** c" (ed h).M.source;
  (* the runs prop republished with the new span *)
  (match DM.string_prop (sink_node h) "runs" with
   | Some runs -> check "runs prop republished" (String.sub runs 0 4 = "0,3,")
   | None -> check "runs prop republished" false);
  (* caret into the **b** construct reveals the delimiters — same nodes,
     only style-class changes *)
  send h (In (E.Pointer { offset = 5; extend = false; upstream = false }));
  let delims =
    List.filter
      (fun (n : DM.node) ->
        match DM.string_prop n "style-class" with
        | Some s -> DM.contains_ic s "ed-delim"
        | None -> false)
      (DM.all_nodes (tree h))
  in
  eqi "two delim nodes" 2 (List.length delims);
  check "delims revealed"
    (List.for_all
       (fun n ->
         match DM.string_prop n "style-class" with
         | Some s -> not (DM.contains_ic s "ed-hidden")
         | None -> false)
       delims);
  check "frag ids stable through reveal"
    (ids0 = List.sort compare (cls_ids h "ed-r"));
  (* moving the caret back out hides them again *)
  send h (In (E.Pointer { offset = 0; extend = false; upstream = false }));
  check "delims hidden again"
    (List.for_all
       (fun (n : DM.node) ->
         match DM.string_prop n "style-class" with
         | Some s -> DM.contains_ic s "ed-hidden"
         | None -> false)
       (cls_nodes h "ed-delim"))

let test_inline_code_padding ~env () =
  let padding h =
    cls_nodes h "ed-line"
    |> List.concat_map (fun line -> DM.children (tree h) line.DM.id)
    |> List.filter_map (fun n ->
      match DM.string_prop n "style-class" with
      | Some cls when DM.contains_ic cls "ed-code" && not (DM.contains_ic cls "ed-hidden") ->
          let side name =
            match Hashtbl.find_opt n.DM.props name, Hashtbl.find_opt n.DM.props "padding-horizontal" with
            | Some (IntValue v), _ | None, Some (IntValue v) -> v
            | _ -> 0 in
          Some (side "padding-left", side "padding-right")
      | _ -> None)
  in
  let move h offset = send h (In (E.Pointer { offset; extend = false; upstream = false })) in
  let h = mount_editor ~env "a `-` b" in
  check "collapsed inline code keeps both outer insets" (padding h = [5, 5]);
  move h 4;
  check "visible backticks only pad the outside of inline code"
    (padding h = [5, 0; 0, 0; 0, 5]);
  send h (In (E.Insert "x"));
  eqs "inline typing stays inside the closing backtick" "a `-x` b" (ed h).M.source;
  move h 0;
  check "leaving inline code restores both insets" (padding h = [5, 5]);
  let multiline = mount_editor ~env "a `x\ny` b" in
  move multiline 4;
  check "a line break keeps the outer insets on both lines"
    (padding multiline = [5, 0; 0, 5; 5, 0; 0, 5])

(* ---------- overlay frame ---------- *)

let test_overlay ~env () =
  let h = mount_editor ~env "ab\ncd" in
  send h
    (Frame
       { E.caret = Some { E.x = 10; y = 4; w = 0; h = 12 }
       ; selection = [ { E.x = 2; y = 4; w = 30; h = 12 } ]
       });
  let t = tree h in
  (* the caret bar appears in a positioned wrapper *)
  (match cls_nodes h "ed-caret" with
   | [ bar ] -> (
       match bar.DM.parent with
       | Some pid ->
           check "caret wrapper positioned"
             (DM.prop t pid "inset-left" = Some (FloatValue 10.)
              && DM.prop t pid "inset-top" = Some (FloatValue 4.))
       | None -> check "caret wrapper positioned" false)
   | _ -> check "caret bar emitted" false);
  (match cls_nodes h "ed-sel" with
   | [ r ] ->
       check "sel rect sized"
         (DM.prop t r.DM.id "width" = Some (IntValue 30)
          && DM.prop t r.DM.id "height" = Some (IntValue 12))
   | _ -> check "sel rect emitted" false);
  (* frame update republishes positions on the same nodes *)
  let ids0 = List.sort compare (cls_ids h "ed-pos") in
  send h
    (Frame
       { E.caret = Some { E.x = 20; y = 16; w = 0; h = 12 }
       ; selection = [ { E.x = 4; y = 16; w = 8; h = 12 } ]
       });
  check "overlay nodes stable" (ids0 = List.sort compare (cls_ids h "ed-pos"));
  (match cls_nodes h "ed-caret" with
   | [ bar ] -> (
       match bar.DM.parent with
       | Some pid ->
           check "caret re-positioned"
             (DM.prop t pid "inset-left" = Some (FloatValue 20.))
       | None -> check "caret re-positioned" false)
   | _ -> check "caret bar still there" false)

(* ---------- extension events through the sink ---------- *)

let test_sink_events ~env () =
  let h = mount_editor ~env "ac" in
  ext_event h "pointer" [ "offset", IntValue 1 ];
  eqi "pointer moves caret" 1 (ed h).M.caret;
  ext_event h "insert" [ "text", StringValue "x" ];
  eqs "insert through sink" "axc" (ed h).M.source;
  (* composition: start -> update -> end commits once *)
  ext_event h "composition" [ "state", StringValue "start" ];
  ext_event h "composition"
    [ "state", StringValue "update"; "text", StringValue "zh" ];
  check "composing range"
    ((ed h).M.composition = Some (2, 4));
  ext_event h "composition"
    [ "state", StringValue "end"; "text", StringValue "中" ];
  eqs "composition commit" "ax中c" (ed h).M.source;
  check "composition cleared" (not (M.composing (ed h)));
  (* focus routes to the caller *)
  ext_event h "focus" [];
  check "focus routed" (List.hd !(h.routed) = "focus");
  (* key events decode + route *)
  ext_event h "key" [ "key", StringValue "Enter" ];
  check "enter routes to split" (List.hd !(h.routed) = "split")

(* ---------- input mapping (unit level) ---------- *)

let test_input_mapping () =
  let routed = ref [] in
  let route = route_of routed in
  let h = E.handle ~route ~conduit:E.no_conduit in
  let m = { (M.create "ab") with M.caret = 1 } in
  let m = h m (E.Insert "x") in
  eqs "insert" "axb" m.M.source;
  (* delete kinds *)
  let m2 =
    h { (M.create "foo bar") with M.caret = 7 }
      (E.Delete E.Del_word_backward)
  in
  eqs "word delete" "foo " m2.M.source;
  (let ml = { (M.create "one two") with M.caret = 4 } in
   let ml = h ml (E.Delete E.Del_line_backward) in
   eqs "line delete" "two" ml.M.source);
  (* decode *)
  (match E.decode "delete"
           (fields [ "kind", StringValue "word-forward" ]) with
   | Some (E.Delete E.Del_word_forward) -> check "decode word-fwd" true
   | _ -> check "decode word-fwd" false);
  check "decode unknown"
    (E.decode "bogus" (fields []) = None);
  (* routed intents *)
  ignore (h m (E.Key (M.key_ev "Enter", false)));
  ignore (h m (E.Key (M.key_ev "Tab", false)));
  ignore
    (h { m with M.caret = 0 } (E.Key (M.key_ev "Backspace", false)));
  ignore (h m (E.Menu "paste"));
  check "routed order"
    (!routed = [ "menu:paste"; "merge"; "indent"; "split" ]);
  (* pointer extend preserves the anchor *)
  let ms = h m (E.Pointer { offset = 0; extend = false; upstream = false }) in
  let ms = h ms (E.Pointer { offset = 2; extend = true; upstream = false }) in
  check "pointer extend" (ms.M.anchor = Some 0 && ms.M.caret = 2);
  (* composition cancel leaves the buffer *)
  let mc = h m (E.Composition (E.Comp_start, "")) in
  let mc = h mc (E.Composition (E.Comp_cancel, "")) in
  eqs "comp cancel" "axb" mc.M.source;
  check "comp cancel clears" (not (M.composing mc));
  (* blur ends a live composition *)
  let mb = h m (E.Composition (E.Comp_start, "")) in
  let mb = h mb E.Blur in
  check "blur ends comp" (not (M.composing mb));
  check "blur routed" (List.hd !routed = "blur");
  (* vertical arrows resolve through the line table: interior moves
     hit-test the adjacent line's midpoint; on the first/last line the
     model is left unchanged so the caller can cross into the
     neighbouring block *)
  let conduit =
    { E.no_conduit with
      caret_rect = (fun ?upstream:_ _ -> Some { E.x = 4; y = 2; w = 0; h = 8 })
    ; offset_at = (fun ~x:_ ~y -> if y < 2 then Some 0 else Some 2)
    }
  in
  let mv = E.handle ~route ~conduit m (E.Key (M.key_ev "ArrowUp", false)) in
  eqi "arrow-up first line no-op" 2 mv.M.caret;
  let mw = M.set_lines (M.create "abcdef") [ (0, 3); (3, 6) ] in
  let mw = { mw with M.caret = 4 } in
  let mv = E.handle ~route ~conduit mw (E.Key (M.key_ev "ArrowUp", false)) in
  eqi "arrow-up hit-tests" 2 mv.M.caret;
  let mv2 =
    E.handle ~route ~conduit { mw with M.caret = 1 }
      (E.Key (M.key_ev ~shift:true "ArrowDown", false))
  in
  (* caret was 1: extending down sets anchor at the old caret *)
  check "shift-down extends"
    (mv2.M.caret = 2 && mv2.M.anchor = Some 1);
  (* consecutive vertical arrows keep the original horizontal goal even
     when an intermediate shorter line clamps the caret *)
  let mg = M.set_lines (M.create (String.make 30 'a')) [ (0, 10); (11, 13); (14, 30) ] in
  let mg = { mg with M.caret = 8 } in
  let seen_x = ref [] in
  let goal_conduit =
    { E.no_conduit with
      caret_rect = (fun ?upstream:_ off ->
        if off = 11 then Some { E.x = 0; y = 20; w = 0; h = 10 }
        else if off = 14 then Some { E.x = 0; y = 40; w = 0; h = 10 }
        else if off = 8 then Some { E.x = 80; y = 0; w = 0; h = 10 }
        else Some { E.x = 20; y = 20; w = 0; h = 10 })
    ; offset_at = (fun ~x ~y ->
        seen_x := x :: !seen_x;
        if y = 25 then Some 13
        else if y = 45 then Some (if x >= 50 then 20 else 16)
        else None)
    }
  in
  let cleared = E.handle ~route ~conduit:goal_conduit (M.set_vertical_goal mg 80) (E.Key (M.key_ev "x", false)) in
  check "horizontal input clears vertical goal" (cleared.M.vertical_goal_x = None);
  let mg = E.handle ~route ~conduit:goal_conduit mg (E.Key (M.key_ev "ArrowDown", false)) in
  eqi "vertical first hop clamps short line" 13 mg.M.caret;
  let mg = E.handle ~route ~conduit:goal_conduit mg (E.Key (M.key_ev "ArrowDown", false)) in
  eqi "vertical second hop restores goal column" 20 mg.M.caret;
  check "vertical goal x retained" (List.rev !seen_x = [ 80; 80 ]);
  let conduit =
    { E.no_conduit with
      caret_rect = (fun ?upstream:_ off ->
        if off = 2 then None
        else Some { E.x = (if off = 1 then 10 else 0)
                  ; y = (if off < 2 then 0 else 40); w = 0; h = 10 })
    ; offset_at = (fun ~x ~y -> if x = 10 then Some (if y = 45 then 4 else 1) else None)
    }
  in
  let step m key = E.handle ~route ~conduit m (E.Key (M.key_ev key, false)) in
  let start = M.select (M.create "a\n\nb") ~anchor:1 ~focus:1 in
  let blank = step start "ArrowDown" in
  let last = step blank "ArrowDown" in
  let back = step last "ArrowUp" in
  check "Vertical arrows cross an unmeasured blank row without losing the column"
    ([blank.M.caret; last.M.caret; back.M.caret; (step back "ArrowUp").M.caret]
     = [2; 4; 2; 1])

(* ---------- U16 unit mode ---------- *)

(* proper JS strings: these literals are byte-strings in the file;
   Platform.decode_utf8_bytes decodes them into real UTF-16 JS strings *)
let js s = Platform.decode_utf8_bytes s

let test_u16 () =
  let s = js "中a文" in (* 3 code units *)
  eqi "u16 len" 3 (String.length s);
  eqi "u16 next" 1 (M.next_off M.U16 s 0);
  eqi "u16 next 2" 2 (M.next_off M.U16 s 1);
  eqi "u16 prev" 2 (M.prev_off M.U16 s 3);
  (* surrogate pair: 😀 occupies 2 code units *)
  let s2 = js "a\xf0\x9f\x98\x80b" in (* a 😀 b *)
  eqi "u16 emoji len" 4 (String.length s2);
  eqi "u16 emoji next" 3 (M.next_off M.U16 s2 1);
  eqi "u16 emoji prev" 1 (M.prev_off M.U16 s2 3);
  eqi "u16 emoji clamp" 1 (M.clamp_caret M.U16 s2 2);
  let m = M.create ~units:M.U16 (js "😀가x") in
  let m = M.select m ~anchor:2 ~focus:2 in
  let selected = M.move m M.Right ~extend:true in
  check "shift-right selects a decomposed Hangul syllable after an emoji"
    (M.selection_range selected = Some (2, 4));
  eqi "shift-left returns to the UTF-16 anchor" 2
    (M.move selected M.Left ~extend:true).caret;
  (* a U16 model edits by code units — the é bug case: a precomposed é
     (1 code unit) must not be treated as 2 *)
  let m = M.create ~units:M.U16 (js "a\xc3\xa9b") in
  eqi "u16 é model len" 3 (String.length m.M.source);
  let m = { m with M.caret = 2 } in
  let m = M.delete_backward m in
  eqs "u16 é backspace" "ab" (m.M.source);
  (* splice/insert at unit offsets round-trips *)
  let m2 = M.create ~units:M.U16 (js "a\xf0\x9f\x98\x80b") in
  let m2 = { m2 with M.caret = 3 } in
  let m2 = M.delete_backward m2 in
  eqs "u16 emoji backspace" "ab" (m2.M.source);
  let m3 = M.insert_text { m2 with M.caret = 1 } (js "中") in
  eqs "u16 insert" (js "a中b") m3.M.source

(* byte semantics stay the default — a byte-string literal steps by
   UTF-8 bytes *)
let test_bytes_default () =
  let m = M.create "中a" in
  check "default is bytes" (m.M.units = M.Bytes);
  eqs "byte insert" "中xa"
    (M.insert_text { m with M.caret = 3 } "x").M.source

(* incremental line table: [lines_step] must emit exactly what a fresh
   [lines_of] produces on every transition, and must return the previous
   list untouched when only caret/selection/composition moved *)
let test_incremental () =
  let src = "alpha **b1** line0\nbeta line1 **b2**\ngamma line2 tail" in
  let m0 = M.create src in
  let cache = Edit_view.line_cache () in
  let ls0 = Edit_view.lines_step cache m0 in
  check "step base == full" (ls0 = Edit_view.lines_of m0);
  (* caret-only move shares runs/lines -> same list object *)
  let m1 = { m0 with M.caret = 3 } in
  let ls1 = Edit_view.lines_step cache m1 in
  check "caret move reuses lines" (ls1 == ls0);
  (* plain-char insert inside line 1: line 0 is reused, line 2 is a
     shifted copy, the whole result equals a full recompute *)
  let pos = String.index src '\n' + 5 in
  let m3 = M.splice m1 pos pos "X" in
  check "splice records dirty span"
    (m3.M.dirty = Some (pos, 0, 1));
  check "splice keeps line count"
    (List.length m1.M.lines = List.length m3.M.lines);
  check "splice keeps shape" (M.shape m1 = M.shape m3);
  let ls3 = Edit_view.lines_step cache m3 in
  check "splice == full" (ls3 = Edit_view.lines_of m3);
  check "splice keeps untouched line" (List.hd ls3 == List.hd ls1);
  (* IME composition keeps the line list *)
  let m4 =
    M.composition_update (M.composition_begin m3 m3.M.caret) ~text:"ab"
  in
  let ls4 = Edit_view.lines_step cache m4 in
  check "ime reuses lines" (ls4 == ls3);
  (* caret inside a `**` construct flips its reveal -> result still
     matches a full recompute *)
  let m2 = { m0 with M.caret = 8 } in
  let ls2 = Edit_view.lines_step cache m2 in
  check "reveal flip == full" (ls2 = Edit_view.lines_of m2);
  check "reveal flip changed frags" (ls2 <> ls0);
  (* newline insert changes the line count -> full recompute path,
     still equal *)
  let m5 = M.splice m0 pos pos "\nx" in
  let ls5 = Edit_view.lines_step cache m5 in
  check "line-count change == full" (ls5 = Edit_view.lines_of m5)

let test_offset_shift_work ~env () =
  List.iter
    (fun count ->
      let source =
        List.init count (fun i -> "Line " ^ string_of_int i ^ " plain text")
        |> String.concat "\n"
      in
      let h = mount_editor ~env ~units:M.U16 source in
      send h (In (E.Insert "x"));
      let d = Lui_runtime.diagnostics (Lui_app.runtime h.s.S.app) in
      check "offset shifts avoid fragment subtree propagation"
        (d.flush_signal_dirty_task_count <= (4 * count) + 64);
      eqs "insertion updates source" ("x" ^ source) (ed h).M.source)
    [10; 500]

let test_multiline_flow ~env ~units () =
  let source = List.init 500 (fun i -> "Line " ^ string_of_int i) |> String.concat "\n" in
  let h = mount_editor ~env ~units source in
  check "plain multiline surface has bounded retained nodes"
    (DM.node_count h.s.S.tree < 64);
  let source_of_surface h =
    cls_nodes h "ed-line"
    |> List.map (fun row ->
      DM.children (tree h) row.DM.id
      |> List.filter (fun n -> not (DM.contains_ic (Option.value (DM.string_prop n "style-class") ~default:"") "ed-pad"))
      |> List.map (fun n -> Option.value (DM.string_prop n "text") ~default:"")
      |> String.concat "")
    |> String.concat "\n"
  in
  check "multiline flow bounds the text reflow region"
    (List.for_all
       (fun n -> List.length (String.split_on_char '\n'
          (Option.value (DM.string_prop n "text") ~default:"")) <= 32)
       (cls_nodes h "ed-r"));
  eqs "multiline flow preserves newline source" source (source_of_surface h);
  send h (In (E.Insert "x"));
  eqs "multiline flow updates source without line nodes" ("x" ^ source) (source_of_surface h);
  let offset = 1 + Option.get (Str_util.index_of source "\nLine 32\n") in
  send h (In (E.Pointer {offset; extend = false; upstream = false}));
  send h (In (E.Insert "\n"));
  eqs "splitting at a flow boundary keeps empty lines" (ed h).M.source (source_of_surface h);
  let source = List.init 65 (fun i ->
    if (i + 1) mod 32 = 0 then "" else string_of_int (i + 1)) |> String.concat "\n" in
  let h = mount_editor ~env ~units source in
  send h (In (E.Insert "\n"));
  eqs "regrouping refreshes a changed row even when its offsets match"
    ("\n" ^ source) (source_of_surface h);
  let prefix = List.init 30 (fun _ -> "plain") |> String.concat "\n" in
  let atomic = "$$" ^ (List.init 20 (fun _ -> "x") |> String.concat "\n") ^ "$$" in
  let h = mount_editor ~env ~units (prefix ^ "\n" ^ atomic ^ "\ntail") in
  eqi "multiline flow does not split a multiline atomic construct" 1 (List.length (cls_nodes h "ed-pill"))

let test_web_flow ~env () =
  test_multiline_flow ~env ~units:M.U16 ();
  let h = mount_editor ~env ~units:M.U16 "first\n\nlast\n" in
  eqi "multiline flow retains one final caret landing pad" 1 (List.length (cls_nodes h "ed-pad"))

let test_pointer_selection ~env () =
  let source = "[[Page]] **bold** [link](https://example.org) tail" in
  let h = mount_editor ~env source in
  let pointer offset extend =
    send h (In (E.Pointer { offset; extend; upstream = false })) in
  pointer 1 false;
  eqi "pointer skips opening bracket pair" 2 (ed h).M.caret;
  pointer 7 false;
  eqi "pointer skips closing bracket pair" 6 (ed h).M.caret;
  pointer 4 false;
  pointer (String.length source) true;
  check "dragging across markup keeps the original text under the pointer"
    (M.selection_range (ed h) = Some (4, String.length source)
     && M.revealed_delims (ed h) = [] && List.length (cls_nodes h "ed-pill") = 1);
  pointer 19 true;
  eqi "dragging into a collapsed link selects the entire link"
    (String.length source - 5) (ed h).M.caret

let test_shifted_pill_click ~env () =
  let h = mount_editor ~env ~units:M.U16 "ab\n[Page](https://example.org)" in
  let pill_id =
    match cls_nodes h "ed-pill" with
    | [pill] -> pill.DM.id
    | _ -> failwith "expected one link pill"
  in
  send h (In (E.Insert "x"));
  check "shifted pill retains node identity" (cls_ids h "ed-pill" = [pill_id]);
  S.press h.s pill_id;
  eqi "pill click uses shifted source offset" 5 (ed h).M.caret;
  eqs "pill click preserves source" "xab\n[Page](https://example.org)" (ed h).M.source;
  check "pill click reveals current link" (cls_nodes h "ed-raw" <> [])

let test_canonical_tag_pill ~env () =
  let repo = "editor-canonical-tag-test" in
  let uuid = "cf8930ea-8c00-40d0-a000-000000000124" in
  let token = "#[[" ^ uuid ^ "]]" in
  let previous_model = !Runtime.read_model in
  let cache = Render_inline.repo_cache repo in
  Hashtbl.replace cache.c_uuid_meta uuid
    (Render_inline.plain_ref_meta "[QA]" true false);
  Runtime.read_model := (fun () -> { (previous_model ()) with Model.repo = Some repo });
  Fun.protect
    ~finally:(fun () ->
      Runtime.read_model := previous_model;
      Hashtbl.remove cache.c_uuid_meta uuid)
    (fun () ->
      let h = mount_editor ~env token in
      let pill =
        match cls_nodes h "ed-pill" with
        | [pill] -> pill
        | _ -> failwith "expected one canonical tag pill"
      in
      check "canonical tag pill displays the tag name"
        (DM.string_prop pill "text" = Some "#[QA]");
      ext_event h "pointer"
        [ "offset", IntValue (String.length token) ];
      send h (In (E.Insert " suffix"));
      eqs "typing beside a canonical tag preserves the reference"
        (token ^ " suffix") (ed h).M.source;
      ext_event h "pointer" [ "offset", IntValue 1; "extend", BoolValue true ];
      S.press h.s pill.DM.id;
      check "shift-clicking a canonical tag never reveals the reference ID"
        (cls_nodes h "ed-raw" = []);
      check "shift-clicking a canonical tag preserves the extended selection"
        (M.selection_range (ed h) = Some (0, String.length (token ^ " suffix"))))

(* scenarios portable across both runtimes — compiled under
   Melange (test_main.js) and under the native test entry *)
let run ~env =
  test_emit_structure ~env ();
  test_canonical_tag_pill ~env ();
  test_empty_line_pad ~env ();
  test_multiline_flow ~env ~units:M.Bytes ();
  test_incremental ();
  test_shape_gated ~env ();
  test_inline_code_padding ~env ();
  test_overlay ~env ();
  test_sink_events ~env ();
  test_input_mapping ();
  test_bytes_default ()

(* web-entry only: UTF-16 code-unit semantics, JS string literals via
   Platform.decode_utf8_bytes, and the bounded retained-node web surface. These call
   mount_editor ~units:M.U16 — under native byte semantics a U16 model
   would mis-step over multi-byte text, so they do not run natively *)
let run_web ~env =
  test_u16 ();
  test_offset_shift_work ~env ();
  test_web_flow ~env ();
  test_pointer_selection ~env ();
  test_shifted_pill_click ~env ()
