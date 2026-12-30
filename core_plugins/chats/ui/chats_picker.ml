open Plugin_api
open Lui_elements
module C = Chats_client
module D = Chats_draft
let get = Runtime.signal_get
let set = Signal.set
let tr = I18n.t
let muted = Ui_theme.gray_token 11

type mode = Closed | Add | Models | Browse | Mention of {prefix:string; suffix:string}
type choice = Model of C.model | Document of (string * Layout_model.payload)
type results = Waiting | Results of choice list | Failed

let provider = function
  | C.Anthropic -> tr "chats/api"
  | p -> C.name p

let models choices query =
  let match_model (m:C.model) = provider m.provider ^ " " ^ m.name ^ " " ^ m.slug in
  let filtered = if query = "" then choices else
    Fuzzy.fuzzy_search ~extract:match_model ~limit:(List.length choices) choices query in
  List.concat_map (fun p ->
    List.filter_map (fun (m:C.model) -> if m.provider = p then Some (Model m) else None) filtered)
    [C.ChatGPT; C.Claude; C.Anthropic; C.Ollama]

(* The two ASCII delimiters have the same length in native bytes and
   browser UTF-16. Keep the untouched suffix when editing inside a sentence. *)
let mention ~before mode text =
  let open String in
  (* TextChanged supplies whole values. Limit the search to the edit, so a
     later [link] or [[page]] cannot hide the trigger. Only slice at ASCII
     delimiters, never at the raw comparison offset. *)
  let rec changed_end i j =
    if i > 0 && j > 0 && text.[i-1] = before.[j-1] then changed_end (i-1) (j-1)
    else i in
  let stop = changed_end (length text) (length before) in
  let trigger = match rindex_from_opt text (stop-1) '[' with
    | Some i when i > 0 && text.[i-1] = '[' -> Some i
    (* When typing the second bracket, the first can match the old suffix. *)
    | Some i when i+1 < length text && text.[i+1] = '[' -> Some (i+1)
    | _ -> None in
  match trigger with
  | Some i ->
      let prefix = sub text 0 (i-1) in
      let suffix = match mode with
        | Mention old when old.prefix = prefix && stop > i -> old.suffix
        | _ when starts_with ~prefix:(prefix ^ "[") before ->
            sub before i (length before - i)
        | _ when starts_with ~prefix before ->
            sub before (i-1) (length before - i + 1)
        | _ -> "" in
      let count = length text - i - 1 - length suffix in
      if count < 0 || not (ends_with ~suffix text) then None else
      let q = sub text (i+1) count in
      if contains q '\n' || contains q ']' then None else
      Some (Mention {prefix; suffix}, q)
  | _ -> None

let create ctx ~id ~repo ~connections ~model ~files ~choose ~settings ~pick ~locked ~resolving ~cite ~load =
  let state initial = Signal.state ctx.Lui_ui.ui_scheduler initial in
  let mode = state Closed and query = state "" and rows = state (Results []) in
  let cursor = state 0 and selection = state None in
  let focus () = Ui_navigation.focus_control (id "draft") in
  let timer = ref None and generation = ref 0 in
  let invalidate () =
    incr generation;
    Option.iter Ui_services.timers_clear_timeout !timer;
    timer := None in
  Signal.on_dispose ctx.ui_scope invalidate;
  let close () = invalidate (); set selection None; set mode Closed; set rows (Results []) in
  let dismiss () = close (); focus () in
  let update raw =
    invalidate ();
    set query raw; set cursor 0;
    let value = Ui_unicode.trim_js_whitespace raw in
    match get mode with
    | Closed | Add -> ()
    | Models -> set rows (Results (models (get connections) value))
    | Browse | Mention _ ->
        set rows Waiting;
        let request = !generation in
        let publish results =
          if request = !generation && Runtime.repo () = repo then Runtime.signal_set rows results in
        timer := Some (Ui_services.timers_timeout (fun () ->
          timer := None;
          let open Js.Promise in
          ignore (Chats_graph.page repo |> then_ (fun chat_page ->
            Split_picker.documents ?exclude_page:chat_page repo value) |> then_ (fun docs ->
            publish (Results (List.map (fun item -> Document item) docs));
            resolve ()) |> catch (fun _ -> publish Failed; resolve ()))) 100) in
  let show next =
    if get mode = next then dismiss () else (set mode next; update "") in
  let on_text before text =
    match mention ~before (get mode) text with
    | Some (next,q) when not (get resolving) -> set mode next; update q
    | _ -> close () in
  let select = function
    | Model m ->
        if List.mem m (get connections) && List.for_all (D.supports m) (get files) then
          (choose m; dismiss ())
    | Document item ->
        let remaining = match get mode with
          | Mention {prefix; suffix} -> Some (prefix ^ suffix)
          | _ -> None in
        close (); load remaining item; focus () in
  let accept () = match get rows with
    | Results items -> Option.iter select (List.nth_opt items (get cursor))
    | _ -> () in
  let move by = match get rows with
    | Results (_::_ as items) ->
        let n = List.length items in
        let index = (get cursor + by + n) mod n in
        set cursor index;
        (match Ui_services.dom_query ("#" ^ id "results"),
               Ui_services.dom_query ("#" ^ id ("pick-" ^ string_of_int index)) with
         | Some scroller, Some row -> Ui_services.dom_scroll_row_into_view ~scroller ~row
         | _ -> ())
    | _ -> () in
  let handle_key = function
    | "Escape" when get mode <> Closed -> dismiss (); true
    | "ArrowDown" when get mode <> Closed && get mode <> Add -> move 1; true
    | "ArrowUp" when get mode <> Closed && get mode <> Add -> move (-1); true
    | _ -> false in
  let submit () = match get mode with
    | Mention _ -> accept (); true
    | _ -> false in
  let handle key =
    let handled = handle_key key in
    if handled then Runtime.flush ();
    handled in
  Ui_services.dom_subscribe_field_key ~scope:ctx.ui_scope ~identifier:(id "picker-search")
    (function "Escape" -> dismiss (); true | _ -> false);
  let icon_button key icon label action =
    Ui_navigation.toolbar_button ~key ~icon ~label:(tr label) ~accessibility_identifier:(id key) action in
  let close_button () = icon_button "close-picker" "x" "chats/cancel" dismiss in
  let action key icon label fn =
    Ui_components.button ~key ~main:`start ~min_width:0 ~size:`sm ~variant:`ghost
      ~accessibility_identifier:(id key) ~data_attrs:["data-keep-selection","true"] ~icon:(`app icon) ~text:(tr label) ~on_press:fn [] in
  let caption value = text ~white_space:`nowrap ~padding_horizontal:6 ~font_size:"0.75rem" ~foreground:muted ~value [] in
  let results =
    reactive (fun data active attachments ->
      match data with
      | Waiting -> caption (tr "chats/searching")
      | Failed -> caption (tr "chats/read-error")
      | Results [] -> caption (tr "search/no-result")
      | Results items ->
          let item i choice =
            let label, icon, checked, disabled, group, detail = match choice with
              | Document (name, target) ->
                  Split_picker.result_label name, (match target with Page _ -> "file-text" | _ -> "circle-dot"),
                  false, false, [], ""
              | Model m ->
                  let group = match List.nth_opt items (max 0 (i-1)) with
                    | Some (Model prev) when i > 0 && prev.provider = m.provider -> []
                    | _ -> [caption (provider m.provider)] in
                  let capabilities = List.filter_map Fun.id
                    [if m.vision then Some (tr "chats/images") else None;
                     if m.pdf then Some (tr "chats/pdf") else None] in
                  let blocked = not (List.for_all (D.supports m) attachments) in
                  m.name, "check", Some m = active, blocked, group,
                  (if blocked then tr "chats/incompatible" else String.concat {js| · |js} capabilities) in
            let key = "pick-" ^ string_of_int i in
            group @ [Ui_components.button ~text:"" ~label ~key ~accessibility_identifier:(id key)
              ~variant:`ghost ~size:`sm ~main:`start ~padding_horizontal:8 ~min_width:0
              ~background:(reactive (fun index -> if index = i then Ui_navigation.field_background
                 else "transparent") (Signal.value cursor))
              ~disabled ~tooltip:label ~on_press:(fun () -> select choice)
              ([text ~white_space:`nowrap ~overflow:`hidden ~text_overflow:`ellipsis ~min_width:0 ~grow:1. ~value:label []] @
               (if detail = "" then [] else [caption detail]) @
               (if checked || (match choice with Document _ -> true | _ -> false)
                then [Lui_elements.icon ~name:(Icons.name_ref icon) ~point_size:14 []] else []))] in
          column ~min_width:0 ~gap:2 (List.concat (List.mapi item items)))
      (Signal.value rows) (Signal.value model) (Signal.value files) in
  let view =
    reactive ~equal:(fun a b -> match a,b with Mention _, Mention _ -> true | _ -> a=b)
      (function
       | Closed -> spacer []
       | Add ->
           column ~gap:2 [
             row ~cross:`center [action "pick-files" "paperclip" "chats/files" (fun () -> close (); pick ());
                                 spacer ~grow:1. []; close_button ()];
             reactive (fun (m:Model.t) -> match m.route_page with
               | None -> spacer []
               | Some p -> action "attach" "file-text" "chats/current-page" (fun () ->
                   cite (D.page p.page_uuid (Model.navigation_title p) p.page_blocks); dismiss ()))
               (Runtime.model_signal ());
             reactive (function None -> spacer [] | Some note ->
               action "selection" "quote" "chats/selection" (fun () -> cite note; dismiss ())) (Signal.value selection);
             action "browse" "search" "chats/find" (fun () -> show Browse)]
       | (Models | Browse | Mention _) as which ->
           let label = tr (if which = Models then "chats/models" else "chats/find") in
           let search = match which with
             | Mention _ -> row ~grow:1. [caption label]
             | _ -> Ui_components.input ~key:"query" ~grow:1. ~min_width:0 ~height:32
                 ~accessibility_identifier:(id "picker-search") ~data_attrs:["data-search-keys","escape"] ~autofocus:true
                 ~placeholder:label ~label ~text_signal:(Signal.value query) ~on_input:update
                 ~on_navigate:(function Next -> move 1 | Previous -> move (-1) | Key _ -> ())
                 ~on_submit:accept [] in
           column ~gap:4 [
             row ~cross:`center [search; close_button ()];
             scroll ~accessibility_identifier:(id "results") ~min_width:0 ~max_height:176 ~min_height:0 [results];
             (if which = Models then action "connections" "settings" "chats/settings"
                 (fun () -> close (); settings ()) else spacer [])])
      (Signal.value mode) in
  let add =
    Ui_components.icon_button ~variant:`ghost ~size:`icon ~width:32 ~height:32 ~min_width:32
      ~data_attrs:["data-keep-selection", "true"] ~disabled_signal:(Signal.value resolving)
      ~accessibility_identifier:(id "files") ~label:(tr "chats/add") ~tooltip:(tr "chats/add")
      ~icon:(`app "plus")
      ~on_pointer_down:(fun _ -> set selection (D.selected ()))
      ~on_press:(fun () ->
        if get selection = None then set selection (D.selected ());
        show Add) [] in
  let picker =
    reactive (function None -> spacer [] | Some (m:C.model) ->
      Ui_components.button ~text:"" ~key:"model" ~accessibility_identifier:(id "model") ~variant:`ghost
        ~size:`sm ~min_width:0 ~max_width:200 ~padding_horizontal:4 ~gap:4
        ~disabled_signal:locked ~label:m.name ~tooltip:m.name ~on_press:(fun () -> show Models)
        [text ~min_width:0 ~white_space:`nowrap ~overflow:`hidden ~text_overflow:`ellipsis ~foreground:muted ~font_size:"0.8125rem" ~value:m.name [];
         icon ~name:(Icons.name_ref "chevron-down") ~point_size:14 ~foreground:muted []])
      (Signal.value model) in
  view, add, picker, on_text, handle, submit, close
