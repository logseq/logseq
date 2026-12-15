(* Web adapter for the logseq-codemirror extension.

   Extension props land after create, so the host element carries a
   __lsCm record and the interior DOM materializes once "source-role"
   arrives (the cm constructor emits it last).

   source-role "block" or "query-code" — interior
   <textarea id=edit-block-<uuid> data-lang>; the host is
   display:contents so the CodeMirror root inserted by the adapter
   keeps the flex slot it had as a direct .code-editor child.
   Code_mirror.mount_async binds the lazy CM6 editor and owns its lifecycle.
   Query edits are sent to the query controller through cm-event.

   source-role "query" — interior
   <pre class=CodeMirror-line contenteditable role=textbox
   spellcheck=false>; input/keydown ride the cm-event channel
   (Enter/Escape preventDefault applies synchronously in the adapter
   listener before emit). *)

open Lui_protocol
open Lui_web_types
module W = Webapi.Dom
module D = Web_dom

type emit_fn = string -> wire_value String_map.t -> unit

external element_to_json : W.Element.t -> D.el = "%identity"
external event_composing : D.ev -> bool = "isComposing" [@@mel.get]

external remove_listener : D.el -> string -> (D.ev -> unit) -> unit =
  "removeEventListener" [@@mel.send]

let set_class el s = W.Element.setClassName el s

type cm_state =
  { doc : W.Document.t
  ; emit : emit_fn
  ; mutable uuid : string
  ; mutable instance_key : string
  ; mutable lang : string
  ; mutable value : string
  ; mutable read_only : bool
  ; mutable role : string
  ; mutable built : bool
  ; mutable composing : bool
  ; mutable composition_cancelled : bool
  ; mutable input_value : string
  ; mutable line : D.el option
  ; mutable listeners : (D.el * string * (D.ev -> unit)) list
  ; mutable unregister_composition : (unit -> unit) option
  }

external cm_state_get : W.Element.t -> cm_state Js.Undefined.t = "__lsCm"
  [@@mel.get]

external cm_state_set : W.Element.t -> cm_state -> unit = "__lsCm"
  [@@mel.set]

let state_of el =
  match Js.Undefined.toOption (cm_state_get el) with
  | Some st -> st
  | None -> invalid_arg "logseq-codemirror: element missing __lsCm state"

let emit_cm st name ?value ?key () =
  let fields =
    String_map.empty |> String_map.add "name" (StringValue name)
  in
  let fields =
    match value with
    | Some v -> String_map.add "value" (StringValue v) fields
    | None -> fields
  in
  let fields =
    match key with
    | Some k -> String_map.add "key" (StringValue k) fields
    | None -> fields
  in
  st.emit "cm-event" fields

(* Properties arrive independently; mount once both role and UUID exist.
   The asynchronous core load observes the completed property batch. *)
let editor_key st =
  if st.instance_key <> "" then st.instance_key else st.uuid

let code_surface st = st.role = "block" || st.role = "query-code"

let mount_block st =
  match st.line with
  | Some textarea when code_surface st && st.uuid <> "" ->
      let query =
        if st.role = "query-code" then
          Some ((fun value -> emit_cm st "input" ~value ()),
                (fun () -> emit_cm st "key" ~key:"Escape" ()))
        else None
      in
      Code_mirror.mount_async ?query ~instance_key:(editor_key st) st.uuid textarea
  | _ -> ()

let build_block el st =
  (* display:contents keeps the textarea + .CodeMirror wrapper in the
     .code-editor row's flex layout exactly where the old direct child
     sat *)
  W.Element.setAttribute "style" "display:contents" el;
  let textarea =
    element_to_json (W.Document.createElement "textarea" st.doc)
  in
  if st.uuid <> "" then D.el_set_id textarea ("edit-block-" ^ st.uuid);
  if st.lang <> "" then D.el_set_attr textarea "data-lang" st.lang;
  D.el_set_value textarea st.value;
  D.el_set_text_content textarea st.value;
  if st.read_only then D.el_set_attr textarea "readonly" "";
  D.el_append_child (element_to_json el) textarea;
  st.line <- Some textarea;
  mount_block st

let build_query el st =
  let line =
    element_to_json (W.Document.createElement "pre" st.doc)
  in
  D.el_set_class line "CodeMirror-line";
  if not st.read_only then D.el_set_attr line "contenteditable" "true";
  D.el_set_attr line "role" "textbox";
  D.el_set_attr line "spellcheck" "false";
  D.el_set_text_content line st.value;
  D.el_append_child (element_to_json el) line;
  st.line <- Some line;
  st.input_value <- st.value;
  let uuid = st.uuid in
  let current () =
    st.role = "query" && st.uuid = uuid
    && (match Js.Undefined.toOption (cm_state_get el) with
        | Some current -> current == st
        | None -> false)
    && (match st.line with Some current -> current == line | None -> false)
    && D.el_is_connected line
  in
  st.unregister_composition <- Some
    (Code_mirror.register_composition_source (fun () ->
         current () && st.composing && Code_mirror.focused_client line));
  let on_input ev =
    if current ()
       && not (st.composition_cancelled || st.read_only || st.composing
               || event_composing ev)
    then begin
      let value = D.el_text_content line in
      if value <> st.input_value then begin
        st.input_value <- value;
        emit_cm st "input" ~value ()
      end
    end
  in
  let on_composition_start _ =
    if current () && not st.read_only then begin
      st.composition_cancelled <- false;
      st.composing <- true
    end
  in
  let on_composition_end ev =
    if current () then begin
      st.composing <- false;
      if st.composition_cancelled then D.el_set_text_content line st.input_value
      else on_input ev;
      st.composition_cancelled <- false
    end
  in
  let on_blur _ =
    if current () && st.composing then begin
      st.composition_cancelled <- true;
      st.composing <- false;
      D.el_set_text_content line st.input_value
    end
  in
  let on_focus _ =
    if current () then st.composition_cancelled <- false
  in
  let on_keydown ev =
    match D.ev_key ev with
    | (("Enter" | "Escape") as key)
      when current ()
           && not (st.read_only || st.composing || event_composing ev) ->
        D.ev_prevent_default ev;
        emit_cm st "key" ~key ~value:(D.el_text_content line) ()
    | _ -> ()
  in
  D.el_on line "input" on_input;
  D.el_on line "keydown" on_keydown;
  D.el_on line "compositionstart" on_composition_start;
  D.el_on line "compositionend" on_composition_end;
  D.el_on line "blur" on_blur;
  D.el_on line "focus" on_focus;
  st.listeners <-
    [ (line, "input", on_input); (line, "keydown", on_keydown)
    ; (line, "compositionstart", on_composition_start)
    ; (line, "compositionend", on_composition_end)
    ; (line, "blur", on_blur); (line, "focus", on_focus) ]

let build el st =
  if st.built then ()
  else begin
    st.built <- true;
    match st.role with
    | "block" | "query-code" -> build_block el st
    | "query" -> build_query el st
    | role ->
        invalid_arg ("logseq-codemirror: unknown source-role " ^ role)
  end

let clear el st =
  Option.iter (fun unregister -> unregister ()) st.unregister_composition;
  st.unregister_composition <- None;
  List.iter
    (fun (target, name, f) -> remove_listener target name f)
    st.listeners;
  st.listeners <- [];
  if code_surface st && st.uuid <> "" then
    Code_mirror.unmount (editor_key st);
  D.el_replace_children (element_to_json el);
  W.Element.removeAttribute "style" el;
  st.line <- None;
  st.composing <- false;
  st.composition_cancelled <- false;
  st.built <- false

(* Focused query drafts survive evaluation snapshots. Block props are
   controlled values, including updates to a mounted CodeMirror doc. *)
let set_property el prop value =
  let st = state_of el in
  match (prop, value) with
  | "uuid", StringValue v -> (
      if st.uuid <> v then clear el st;
      st.uuid <- v;
      if st.role <> "" then build el st;
      match (st.line, st.role) with
      | Some line, ("block" | "query-code") ->
          D.el_set_id line ("edit-block-" ^ v);
          mount_block st
      | _ -> ())
  | "lang", StringValue v -> (
      st.lang <- v;
      match (st.line, st.role) with
      | Some line, ("block" | "query-code") ->
          D.el_set_attr line "data-lang" v;
          Code_mirror.set_language (editor_key st) v
      | _ -> ())
  | "value", StringValue v -> (
      st.value <- v;
      if code_surface st then
        Code_mirror.set_controlled_value (editor_key st) v;
      match st.line with
      | Some line when st.role = "query" && st.composing ->
          st.composition_cancelled <- true;
          st.input_value <- v;
          if D.el_text_content line <> v then D.el_set_text_content line v
      | Some line
        when (match D.active_element () with
              | Some a -> a != line
              | None -> true) -> (
          match st.role with
          | "query" ->
              st.input_value <- v;
              if D.el_text_content line <> v then D.el_set_text_content line v
          | _ -> if D.el_value line <> v then D.el_set_value line v)
      | _ -> ())
  | "read-only", BoolValue b -> (
      st.read_only <- b;
      match st.role with
      | "block" | "query-code" ->
          (match st.line with
           | Some line ->
               if b then D.el_set_attr line "readonly" ""
               else D.el_remove_attr line "readonly"
           | None -> ());
          if st.uuid <> "" then Code_mirror.set_read_only (editor_key st) b
      | "query" -> (
          match st.line with
          | Some line ->
              if b then D.el_remove_attr line "contenteditable"
              else D.el_set_attr line "contenteditable" "true"
          | None -> ())
      | _ -> ())
  | "instance-key", StringValue v ->
      if st.instance_key <> v then clear el st;
      st.instance_key <- v;
      if st.role <> "" then build el st
  | "source-role", StringValue v ->
      if v <> "" then begin
        if st.role <> v then clear el st;
        st.role <- v;
        build el st
      end
  | "style-class", StringValue v -> set_class el v
  | "accessibility-identifier", StringValue v ->
      W.Element.setAttribute "id" v el
  | _ -> ()

let remove_property el prop =
  match prop with
  | "source-role" -> ()
  | "read-only" -> set_property el prop (BoolValue false)
  | "accessibility-identifier" -> W.Element.removeAttribute "id" el
  | _ -> set_property el prop (StringValue "")

let cleanup el =
  match Js.Undefined.toOption (cm_state_get el) with
  | None -> ()
  | Some st ->
      clear el st

let adapter : web_extension_adapter =
  { web_extension_create =
      (fun _node document emit ->
        let el = W.Document.createElement "div" document in
        cm_state_set el
          { doc = document
          ; emit
          ; uuid = ""
          ; instance_key = ""
          ; lang = ""
          ; value = ""
          ; read_only = false
          ; role = ""
          ; built = false
          ; composing = false
          ; composition_cancelled = false
          ; input_value = ""
          ; line = None
          ; listeners = []
          ; unregister_composition = None
          };
        el)
  ; web_extension_set_property = set_property
  ; web_extension_remove_property = remove_property
  ; web_extension_cleanup = cleanup
  }
