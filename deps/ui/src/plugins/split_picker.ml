(* The destination owns its input and results. No palette or global search state. *)
open Lui_elements
module L = Layout_model
module C = Core_plugins

type target = Document of L.payload | Create of string | Launch of (unit -> L.payload)
type choice = { title : string; icon : string; target : target }
type results = Searching | Ready of string * choice list | Failed

let result_label title =
  String.split_on_char '\n' title
  |> List.map String.trim
  |> List.filter ((<>) "")
  |> String.concat " "

let extension_panes : (unit -> (string * string) list) ref = ref (fun () -> [])

let plugins model query =
  let items = Pane_plugins.available model |> List.map (fun ((p : C.plugin), icon, create) ->
    { title = I18n.t p.label; icon; target = Launch create }, (if p.id = C.Chats then "Chats ChatGPT Claude Ollama" else C.name p.id)) in
  let items = items @ List.map (fun (id, title) ->
    { title; icon = "puzzle"; target = Document (L.Plugin (id, None)) }, id) (!extension_panes ()) in
  let items = items @ List.map (fun (key, title) ->
    { title; icon = "puzzle"; target = Document (C.sdk_pane key) }, key)
    (Plugin_popup_view.destinations ()) in
  let extract (item, name) = item.title ^ " " ^ name in
  List.map fst (if query = "" then items else Fuzzy.fuzzy_search ~extract ~limit:8 items query)

let document ~recent row =
  let uuid = match Wire.map_get_uuid row "block/uuid" with
    | Some _ as id -> id | None -> Wire.map_get_string row "block/uuid" in
  let title = List.find_map (Wire.map_get_string row)
    ["navigation-title"; "block.temp/unique-title"; "block.temp/original-title"; "block/title"] in
  match uuid, title with
  | Some id, Some title when title <> "" ->
      let page = recent || Wire.get row "page?" = Some (Wire.Bool true) in
      Some { title; icon = (if page then "file-text" else "circle-dot");
             target = Document (if page then L.Page id else L.Block id) }
  | _ -> None

let result_limit = 12
let candidate_limit = 100

let search ?(limit = result_limit) repo query =
  if query = "" then
    let ids = Page_navigation.recent_ids_of_storage repo |> List.map (fun i -> Wire.Int i) in
    Runtime.invoke "thread-api/get-recent-pages" [Wire.String repo; Wire.List ids]
  else
    let config = (Runtime.model ()).Model.graph_config in
    let accents = "feature/enable-search-remove-accents?" in
    let options = Wire.Map [
      Wire.kw "built-in?", Wire.Bool true; Wire.kw "limit", Wire.Int limit;
      Wire.kw "search-limit", Wire.Int candidate_limit;
      Wire.kw "enable-snippet?", Wire.Bool false;
      Wire.kw accents, Wire.Bool (Wire.get config accents <> Some (Wire.Bool false)) ] in
    Runtime.invoke "thread-api/search-blocks" [Wire.String repo; Wire.String query; options]

let excluded_page page row payload =
  Wire.map_get_uuid row "block/page" = Some page ||
  match payload with
  | L.Page uuid | L.Block uuid -> uuid = page
  | _ -> false

let documents ?exclude_page repo query =
  let open Promise_ext in
  (* Filter the worker’s candidate set before applying the picker row limit. *)
  let limit = if Option.is_some exclude_page then candidate_limit else result_limit in
  let* rows = search ~limit repo query in
  let docs = Wire.elems rows |> List.filter_map (fun row ->
    match document ~recent:(query = "") row with
    | Some {title; target=Document payload; _} ->
        if Option.fold ~none:false ~some:(fun page -> excluded_page page row payload) exclude_page
        then None
        else Some (title, payload)
    | _ -> None) in
  Js.Promise.resolve (if query = "" then docs else List.take result_limit docs)

let view ~leaf ~choose ~cancel : t = scoped (fun ctx ->
  let state initial = Signal.state ctx.Lui_ui.ui_scheduler initial in
  let query = state "" and results = state Searching and cursor = state 0 in
  let repo = Runtime.repo () in
  let timer = ref None and generation = ref 0 in
  let invalidate () =
    incr generation;
    Option.iter Ui_services.timers_clear_timeout !timer;
    timer := None in
  Signal.on_dispose ctx.ui_scope invalidate;
  let choices model results =
    let title = match results with Ready (q, _) -> q | _ -> "" in
    let title_key = Ui_unicode.name_key title in
    let documents = match results with
      | Searching | Failed -> []
      | Ready ("", rows) ->
          let contents = { title = I18n.t "page/contents"; icon = "list";
                           target = Document (L.Page "Contents") } in
          contents :: List.filter (function
            | { target = Document (L.Page _); title; _ } -> Fuzzy.lowercase_host title <> "contents"
            | _ -> true) rows
      | Ready (_, rows) when not (List.exists (function
          | { target = Document (L.Page _); title = name; _ } ->
              Ui_unicode.name_key name = title_key
          | _ -> false) rows) ->
          rows @ [{ title = I18n.t1 "split.search/create-page" title;
             icon = "plus"; target = Create title }]
      | Ready (_, rows) -> rows in
    plugins model title @ documents in
  (* Keep the entire previous list mounted until the matching answer arrives.
     Old results must never activate against a different input. *)
  let matches_query = function
    | Ready (q, _) -> q = String.trim (Runtime.signal_get query)
    | Searching | Failed -> false in
  let current () =
    let data = Runtime.signal_get results in
    if matches_query data then choices (Runtime.model ()) data else [] in
  let select item =
    invalidate ();
    match item.target with
    | Create title ->
        let request = !generation in
        Signal.set results Searching;
        let open Js.Promise in
        ignore (Sdk_util.create_page_for_repo ~origin:User_edit repo title
          |> then_ (fun created ->
            if request = !generation && Runtime.repo () = repo then
              (match created with
               | Some (uuid, _) -> choose (L.Page uuid)
               | None -> Runtime.signal_set results Failed);
            resolve ())
          |> catch (fun error ->
            Ui_services.log_error ("Split page creation failed", error);
            if request = !generation then Runtime.signal_set results Failed;
            resolve ()))
    | Document (L.Block uuid) ->
        let request = !generation in
        let invoke name args = Subs_state.task_of_promise (Runtime.invoke name args) in
        let open Js.Promise in
        ignore (Subs_state.promise_of_task (Block_reveal.resolve ~invoke repo uuid)
          |> then_ (fun reveal ->
            if request = !generation && Runtime.repo () = repo then begin
              match reveal with
              | Some { Block_reveal.zoom = false; page_uuid = Some page; target_uuid } ->
                  choose (L.Anchored_page (page, "ls-block-" ^ target_uuid))
              | Some target -> choose (L.Page target.target_uuid)
              | None -> Runtime.signal_set results Failed
            end;
            resolve ())
          |> catch (fun error ->
            Ui_services.log_error ("Split block reveal failed", error);
            if request = !generation then Runtime.signal_set results Failed;
            resolve ()))
    | Document payload -> choose payload
    | Launch create -> choose (create ()) in
  (* Return can arrive while the debounced query is still in flight. *)
  let pending = ref false in
  let submit () =
    match List.nth_opt (current ()) (Runtime.signal_get cursor) with
    | Some item -> select item
    | None -> pending := Runtime.signal_get results <> Failed in
  let update raw =
    pending := false;
    invalidate ();
    Signal.set query raw;
    Signal.set cursor 0;
    let q = String.trim raw and request = !generation in
    let publish value =
      if request = !generation && Runtime.repo () = repo then begin
        Runtime.signal_set results value;
        if !pending then (pending := false; submit ())
      end in
    timer := Some (Ui_services.timers_timeout (fun () ->
      timer := None;
      let open Js.Promise in
      ignore (search repo q |> then_ (fun rows ->
        let rows = match rows with
          | Wire.List xs | Wire.Array xs -> xs
          | _ -> failwith "Invalid split search result" in
        publish (Ready (q, List.filter_map (document ~recent:(q = "")) rows
                     |> List.take (if q = "" then 5 else 12)));
        resolve ()) |> catch (fun err ->
          Ui_services.log_error ("Split search failed", err);
          publish Failed;
          resolve ()))) (if q = "" then 0 else 100)) in
  let navigate = function
    | Key { key = "Escape"; _ } -> cancel ()
    | Key _ -> ()
    | (Next | Previous) as direction ->
        pending := false;
        let count = List.length (current ()) in
        if count > 0 then Signal.update cursor (fun i ->
          (i + count + (if direction = Next then 1 else -1)) mod count) in
  let destinations = Logseq_el.own ctx (Signal.cutoff ( = )
    (Logseq_el.own ctx (Signal.map (fun _ -> Plugin_popup_view.destinations ())
      (Plugin_host.dirty_value ctx.Lui_ui.ui_scheduler)))) in
  let suffix = string_of_int leaf in
  let input_id = "split-search-" ^ suffix in
  Ui_services.dom_subscribe_field_key ~scope:ctx.ui_scope ~identifier:input_id
    (function "Escape" -> cancel (); true | _ -> false);
  let prompt = I18n.t "split.search/placeholder" in
  column ~key:("split-picker-" ^ suffix) ~grow:1. ~padding:16 ~gap:8 ~min_width:0 ~min_height:0
    [ Ui_components.with_props
        [Ui_components.Prop.focus_shadow Ui_navigation.field_focus]
        (Ui_components.input ~key:"search" ~accessibility_identifier:input_id
        ~data_attrs:["data-search-keys", "escape"] ~label:prompt ~placeholder:prompt ~autofocus:true ~height:40 ~padding_horizontal:12
        ~corner_radius:10 ~text:(reactive (Signal.value query))
        ~on_appear:(fun () -> update (Runtime.signal_get query))
        ~on_input:update ~on_navigate:navigate
        ~on_submit:submit [])
    ; scroll ~grow:1. ~min_height:0
        [ reactive ~equal:(fun (a, r, ps) (b, r2, ps2) ->
            a.Model.graph_config == b.Model.graph_config && r == r2 && ps = ps2)
          (fun model data _ ->
            let rows = choices model data in
            let notice = match data, rows with
              | Failed, _ -> [text ~value:(I18n.t "search/select-error") []]
              | Ready _, [] -> [text ~value:(I18n.t "search/no-result") []]
              | _ -> [] in
            column ~gap:2 (List.mapi (fun i item ->
              let key = "split-result-" ^ suffix ^ "-" ^ string_of_int i in
              let background n = if i = n then "var(--lx-gray-04)" else "transparent" in
              let button = Ui_components.button ~key ~accessibility_identifier:key
                ~variant:`ghost ~transition:"color 150ms" ~main:`start ~text_alignment:`start ~height:36 ~min_width:0
                ~background:(reactive background (Signal.value cursor))
                ~on_pointer_enter:(fun _ -> if matches_query data then Signal.set cursor i)
                ~icon:(`app item.icon) ~text:(result_label item.title) ~on_press:(fun () ->
                  Option.iter select (List.nth_opt (current ()) i)) [] in
              Ui_components.with_props Ui_components.Prop.[white_space `nowrap; overflow `hidden; text_overflow `ellipsis]
                (Ui_parts.string_prop Lui_protocol.HoverBackground
                   ~value:(reactive background (Signal.value cursor)) button)) rows @ notice))
            (Runtime.model_signal ()) (Signal.value results) destinations ] ])
