open Plugin_api
open Lui_elements
open Promise_ext
module G = Chats_graph
module C = Chats_client
module H = Chats_host
module D = Chats_draft
module Context = Chats_context

type panel = Chat | History of G.thread list | Account | Access | Preview of C.file
type phase = Idle | Loading | Signing_in | Signing_out | Streaming | Saving | Unsaved of G.turn

(* A tab switch cancels the model request and revokes its grant. A local
   graph write can still complete, so the next mount observes the same result. *)
type conversation_state = {
  mutable editor : D.t;
  mutable outgoing : D.t option;
  mutable paused : D.t list;
  mutable model : C.model option;
  mutable thread : G.thread option;
  mutable messages : G.message list;
  mutable save : (G.turn * unit Js.Promise.t) option;
}

let conversations = Hashtbl.create 4

let reconcile repo layout =
  let module L = Layout_model in
  Hashtbl.filter_map_inplace (fun (graph, id) value ->
    let live (leaf : L.leaf) = leaf.leaf_id = id && leaf.payload = Catalog.chats in
    if Some graph = repo && List.exists (fun (w : L.workspace) ->
      List.exists live (L.workspace_leaves w) ||
      List.exists (fun (f : L.floating) -> live f.flo_leaf) w.floating) layout.L.workspaces
    then Some value else None) conversations

let observe_layout context ms layout =
  let chat_graph = Logseq_el.own context (Signal.cutoff ( = )
    (Logseq_el.own context (Signal.map (fun (m : Model.t) ->
       if Catalog.enabled Chats m then m.repo else None) ms))) in
  let chats = Signal.subscribe ~emit_initial:true
    (Logseq_el.own context (Signal.map2 (fun repo current -> repo, current)
       chat_graph (Layout_state.layout layout)))
    (fun (repo, current) -> reconcile repo current) in
  Signal.on_dispose context.ui_scope (fun () -> Signal.dispose_subscription chats)

let shutdown () = Hashtbl.clear conversations; C.shutdown ()
let tr = I18n.t
let usage () = Ui_services.env_open_url "https://chatgpt.com/settings/usage"
let chrome_icon = Ui_navigation.toolbar_button
let get = Runtime.signal_get
let set = Signal.set
let muted = Ui_theme.gray_token 11
let hint s = text ~font_size:"0.8125rem" ~foreground:muted ~white_space:`pre_wrap ~value:s []

let empty_conversation () =
  { editor = D.empty; outgoing = None; paused = [];
    model = List.nth_opt !C.models 0; thread = None; messages = []; save = None }

let conversation leaf_id repo ctx ~frame =
  let state initial = Signal.state ctx.Lui_ui.ui_scheduler initial in
  let id suffix = Printf.sprintf "chats-%d-%s" leaf_id suffix in
  let alive = ref true and cancel = ref ignore in
  let current () = !alive && Runtime.repo () = repo && Catalog.enabled Chats (Runtime.model ()) in
  let saved = match Hashtbl.find_opt conversations (repo, leaf_id) with
    | Some saved -> saved
    | None ->
        let saved = empty_conversation () in
        Hashtbl.add conversations (repo, leaf_id) saved;
        saved in
  let files = state saved.editor.files and wide = state false and recent = state [] in
  let notes = state saved.editor.notes and reading = state false and resolving = state false in
  let paused = state saved.paused in
  let recall = ref None in
  let endpoint = state (Option.value ~default:"http://localhost:11434"
    (Platform.local_storage_get "chats.ollama")) in
  let connections = state !C.models in
  let draft = state saved.editor.text and problem = state "" in
  let thread = state saved.thread and messages = state saved.messages and pending = state saved.outgoing in
  saved.editor <- D.empty;
  saved.outgoing <- None;
  saved.paused <- [];
  let busy = Logseq_el.own ctx (Signal.map2 (||) (Signal.value reading) (Signal.value resolving)) in
  let preview = state [] and panel = state Chat and phase = state Idle in
  let module Stream = Chats_stream in
  let stream = Stream.create () and timer = ref None in
  let cancel_timer () =
    Option.iter Ui_services.timers_clear_timeout !timer;
    timer := None in
  let clear_stream () = cancel_timer (); Stream.reset stream in
  let publish () = cancel_timer (); set preview (Stream.snapshot stream) in
  let model = state (if Option.exists (fun m -> List.mem m !C.models) saved.model then saved.model else None) in
  let ps = Signal.value phase and ms = Signal.value model in
  let context = Context.create () in
  let grant () = H.grant leaf_id in
  let access_version = state 0 in
  H.observe ctx.ui_scope (fun () ->
    if !alive then set access_version (get access_version + 1));
  let finish_turn () = H.finish leaf_id in
  let revoke () = H.revoke leaf_id in
  let choose (m:C.model) =
    Context.bind context m;
    if m.provider <> C.ChatGPT then revoke ();
    set model (Some m); set panel Chat; set problem "" in
  let snapshot () = { D.text = get draft; files = get files; notes = get notes } in
  let edit (item:D.t) =
    recall := None;
    set draft item.text; set files item.files; set notes item.notes in
  let hold item = set paused (item :: get paused) in
  let interrupt () =
    Option.iter (fun item ->
      if snapshot () = D.empty && not (get reading || get resolving) then edit item else hold item) (get pending);
    set pending None in
  let stop () =
    !cancel (); cancel := ignore; finish_turn ();
    interrupt ();
    saved.save <- None;
    clear_stream ();
    set preview [];
    set phase Idle in
  Signal.on_dispose ctx.ui_scope (fun () ->
    alive := false;
    Context.reset context;
    clear_stream ();
    if get phase = Streaming then interrupt ();
    saved.editor <- snapshot ();
    saved.outgoing <- get pending;
    saved.paused <- get paused;
    saved.thread <- get thread;
    saved.messages <- get messages;
    saved.model <- get model;
    !cancel ();
    revoke ());
  C.observe ctx.ui_scope (fun () ->
    set connections !C.models;
    if Option.exists (fun m -> not (List.mem m !C.models)) (get model)
    then (Context.reset context; revoke (); set model None));
  let button ?(variant=`ghost) ?icon name label on_press =
    Ui_components.button ~key:name ~accessibility_identifier:(id name)
      ~text:label ?icon ~variant ~size:`sm ~corner_radius:9 ~on_press [] in
  let header_control name icon label action =
    chrome_icon ~key:name ~icon ~label:(tr label)
      ~accessibility_identifier:(id name) ~disabled_signal:(reactive (fun phase busy -> phase <> Idle || busy) ps busy) action in
  let run f error =
    ignore (f () |> Js.Promise.catch (fun _ ->
      if current () then (error (); Runtime.flush ());
      Js.Promise.resolve ())) in
  let load op publish =
    set phase Loading;
    set problem "";
    run (fun () ->
      let* result = op () in
      if current () then (publish result; set phase Idle; Runtime.flush ());
      Js.Promise.resolve ())
      (fun () -> set problem (tr "chats/read-error"); set phase Idle) in
  let refresh_recent () =
    run (fun () ->
      let* threads = G.history repo in
      if current () then (set recent (List.take 3 threads); Runtime.flush ());
      Js.Promise.resolve ()) (fun () -> set problem (tr "chats/read-error")) in
  let observe_save ((turn : G.turn), result) =
    set preview [turn.answer];
    set phase Saving;
    set problem "";
    run (fun () ->
      let* () = result in
      if current () then begin
        saved.save <- None;
        set thread (Some turn.thread);
        set messages (get messages @ [{ G.role = User; text = turn.question };
                                       { G.role = Assistant; text = turn.answer }]);
        set pending None; set preview [];
        set phase Idle;
        Runtime.flush ();
        Option.iter (fun m -> Context.prefetch context m (get messages)) (get model)
      end;
      Js.Promise.resolve ())
      (fun () ->
        set phase (Unsaved turn);
        set problem (tr "chats/save-error"))
  in
  let save turn =
    let attempt = turn, G.save repo ~current turn in
    saved.save <- Some attempt;
    observe_save attempt
  in
  let receive event =
    if current () then match event with
    | C.Connected m ->
        if m.provider = C.Ollama then Platform.local_storage_set "chats.ollama" (get endpoint);
        set phase Idle; choose m;
        if get wide then refresh_recent ()
    | C.Signed_out -> set phase Idle; set panel Chat
    | C.Error reason ->
        stop ();
        set problem (tr ("chats/" ^ reason))
    | C.Reset -> clear_stream (); set preview []
    | C.Delta delta ->
        if Stream.append stream delta then publish ()
        else if !timer = None then
          timer := Some (Ui_services.timers_timeout (fun () ->
            timer := None;
            if current () then (publish (); Runtime.flush ())) 40)
    | C.Complete (answer, _) ->
        cancel := ignore;
        finish_turn ();
        let question = Ui_unicode.trim_js_whitespace (Option.get (get pending)).text in
        clear_stream ();
        save (G.turn ~provider:(C.name (Option.get (get model)).provider) (get thread) question answer)
  in
  let start task f =
    set problem ""; set phase task;
    cancel := f receive
  in
  Option.iter observe_save saved.save;
  let submit () =
    let update = snapshot () in
    if D.ready update && not (get reading || get resolving) then
      match get phase, get model with
      | ((Idle | Streaming) as status), Some m ->
          let item = if status = Streaming then D.steer (Option.get (get pending)) update else update in
          (* Check the combined request before interrupting a valid stream. *)
          (match Result.bind (D.validate m item)
                   (Context.prepare context ~history:(get messages) ~grant:(grant ()) ~model:m ~files:item.files) with
           | Error reason -> set problem (tr reason)
           | Ok request ->
               if status = Streaming then begin
                 (* Keep the grant for this message, never its previous approval. *)
                 !cancel (); Option.iter H.cancel_pending (grant ());
                 clear_stream (); set preview []
               end;
               edit D.empty;
               set pending (Some item);
               start Streaming request)
      | _ -> () in
  let uploads = Queue.create () in
  let rec read_next () =
    match Queue.take_opt uploads with
    | None -> set reading false; Runtime.flush ()
    | Some selected ->
    let fail key = if current () then (set problem (tr key); read_next ()) in
    let mime (f:Ui_services.file) =
      match String.lowercase_ascii (Filename.extension f.file_name) with
      | ".png" -> "image/png" | ".jpg" | ".jpeg" -> "image/jpeg"
      | ".gif" -> "image/gif" | ".webp" -> "image/webp"
      | ".pdf" -> "application/pdf"
      | ".txt" | ".md" | ".markdown" | ".org" | ".json" | ".csv" | ".tsv" | ".log" -> "text/plain"
      | _ -> "" in
      let total = List.fold_left (fun n (f:C.file) -> n + f.size) 0 (get files) in
      let size = List.fold_left (fun n (f:Ui_services.file) -> n +. f.file_size) (float total) selected in
      if List.exists (fun f -> mime f = "") selected then fail "chats/file-invalid"
      else if not (D.files_fit (List.length selected + List.length (get files)) size) then fail "chats/file-large"
      else begin
        set reading true;
        let read (f:Ui_services.file) =
          Ui_task.bind (f.file_binary ()) (fun payload ->
            let size = String.length payload in
            if size = 0 || float size <> f.file_size then Ui_task.reject (Failure "Invalid file size")
            else Ui_task.resolve {C.filename=f.file_name; mime=mime f; data=H.base64 payload; size}) in
        let task = Ui_task.all (Array.map read (Array.of_list selected)) in
        ignore (Ui_task.catch (Ui_task.bind task (fun items ->
          if current () then begin
            let combined = get files @ Array.to_list items in
            if C.text_fits [] combined then set files combined
            else set problem (tr "chats/text-large");
            read_next ()
          end;
          Ui_task.resolve ())) (fun _ -> fail "chats/file-invalid"; Ui_task.resolve ()))
      end in
  let attach_files selected =
    if current () && get model <> None && get panel = Chat && selected <> [] then
      match get phase with
      | Idle | Streaming | Saving | Unsaved _ ->
          Queue.add selected uploads;
          if not (get reading) then (set problem ""; read_next ())
      | _ -> () in
  H.listen ctx.ui_scope leaf_id attach_files;
  if not Platform.desktop then
    Ui_services.dom_subscribe_document_event ~scope:ctx.ui_scope ~capture:true "paste"
      (fun ev ->
        if not ev.has_files && Option.exists (fun (el:Ui_services.el) ->
            el.closest ("#" ^ id "draft") <> None) ev.target then
          Option.iter (fun file -> ev.prevent_default (); ev.stop_immediate (); attach_files [file])
            (D.pasted (ev.clipboard_get "text/plain")));
  let pick () = Ui_services.files_pick_files ~multiple:true
      ~accept:".png,.jpg,.jpeg,.webp,.gif,.pdf,.txt,.md,.markdown,.org,.json,.csv,.tsv,.log" attach_files in
  let focus () = Ui_navigation.focus_control (id "draft") in
  let cite citation =
    if not (D.has_citation citation (get notes)) then set notes (get notes @ [citation]) in
  let load_reference prefix item =
    let before = get draft in
    let* citation = D.load repo item in
    if current () then begin
      cite citation;
      Option.iter (fun s -> if get draft = before then set draft s) prefix;
      set resolving false;
      Runtime.flush ()
    end;
    Js.Promise.resolve () in
  let picker, add, model_picker, on_text, handle, accept_reference, close =
    Chats_picker.create ctx ~id ~repo ~resolving ~connections ~model ~files ~choose ~pick
      ~settings:(fun () -> set panel Account)
      ~locked:(Logseq_el.own ctx (Signal.map ((<>) Idle) ps))
      ~cite ~load:(fun prefix item ->
        if not (get resolving) then begin
          set resolving true;
          run (fun () -> load_reference prefix item)
            (fun () -> set resolving false; set problem (tr "chats/read-error"))
        end) in
  let select thread' items =
    Context.reset context;
    close ();
    set thread thread'; set messages items; set panel Chat;
    edit D.empty; set paused []; set problem "" in
  let open_thread t =
    let read () =
      let* items = G.messages repo t in
      let* () = Outliner_ops.prefetch_title_refs ~current repo
          (List.map (fun (m:G.message) -> m.text) items) in
      Js.Promise.resolve items in
    if get phase = Idle && not (get reading || get resolving) then load read (select (Some t)) in
  let history () =
    close ();
    match get panel with
    | History _ -> set panel Chat
    | _ -> load (fun () -> G.history repo) (fun threads -> set panel (History threads)) in
  let header =
    row ~grow:1. ~cross:`center ~min_width:0 ~gap:2
      [ text ~grow:1. ~min_width:0 ~line_clamp:1 ~font_weight:550 ~font_size:"0.875rem"
          ~value:(reactive (function
            | Some (t : G.thread) -> t.title
            | None -> tr "settings.core-plugins/chats") (Signal.value thread)) []
      ; header_control "history" "history" "chats/history" history
      ; header_control "new" "square-plus" "chats/new" (fun () -> select None []; if get wide then refresh_recent ())
      ; header_control "account" "dots" "chats/settings"
          (fun () -> close (); set panel (if get panel = Account then Chat else Account))
      ] in
  let connect provider =
    if get phase = Idle then start Signing_in (C.sign_in provider (Ui_unicode.trim_js_whitespace (get endpoint))) in
  let waiting () = column ~gap:8 ~cross:`center
    [hint (tr "chats/waiting"); button "cancel" (tr "chats/cancel") stop] in
  let pairing () = match H.pairing with
    | None -> spacer []
    | Some code ->
        column ~gap:6
          [hint (tr "chats/pair-info");
           button ~icon:(`app "copy") "copy-command" (tr "chats/copy-command")
             (fun () -> Ui_services.clipboard_copy (H.command ()));
           Ui_components.form_input ~key:"pair" ~height:36 ~accessibility_identifier:(id "pair")
             ~placeholder:(tr "chats/pair") ~label:(tr "chats/pair") ~text:""
             ~on_input:(fun value -> code := Ui_unicode.trim_js_whitespace value) []] in
  let login () =
    let entry provider title icon key =
      reactive (fun models ->
        match List.find_opt (fun (m:C.model) -> m.provider = provider) models with
        | Some m -> button ~variant:`secondary ~icon:(`app "check") key title (fun () -> choose m)
        | None -> button ~variant:`secondary ~icon:(`app icon) key title (fun () -> connect provider))
        (Signal.value connections) in
    column ~gap:8 ~max_width:400
      [pairing ();
       entry C.ChatGPT (tr "chats/sign-in") "messages" "signin";
       entry C.Claude (tr "chats/claude") "external-link" "claude";
       entry C.Anthropic (tr "chats/anthropic") "key" "anthropic";
       entry C.Ollama (tr "chats/ollama") "device-desktop" "ollama";
       hint (tr "chats/privacy")] in
  let recent_view =
    reactive (fun items -> if items = [] then spacer [] else
      column ~gap:4 ~margin_top:14
        (hint (tr "chats/recent") :: List.map (fun (t:G.thread) ->
           Ui_components.button ~key:t.uuid ~main:`start ~variant:`ghost ~size:`sm
             ~icon:(`app "message") ~text:t.title ~on_press:(fun () -> open_thread t) []) items))
      (Signal.value recent) in
  let welcome () =
    column ~grow:1.
      ~min_height:0 ~gap:12 ~main:`center ~cross:`center ~padding_horizontal:12
      [icon ~name:(Icons.name_ref "messages") ~point_size:32 ~foreground:muted [];
       reactive (fun w -> text ~font_size:(if w then "1.75rem" else "1.375rem")
         ~font_weight:600 ~value:(tr "chats/welcome") []) (Signal.value wide);
       reactive (function
         | Some _ -> column ~gap:6 ~cross:`center
             [hint (tr "chats/storage"); if_ ~test:(Signal.value wide) recent_view]
         | None -> reactive (function Signing_in -> waiting () | _ -> login ()) ps) ms] in
  let copy s =
    chrome_icon ~key:"copy" ~icon:"copy" ~label:(tr "chats/copy")
      ~accessibility_identifier:(id "copy") (fun () -> Ui_services.clipboard_copy s) in
  let question s =
    row ~main:`end_ ~margin_left:24
      [text ~background:Ui_navigation.field_background ~corner_radius:15
          ~padding_horizontal:14 ~padding_vertical:9 ~white_space:`pre_wrap ~value:s []] in
  let answer s =
    column ~gap:4 [Chats_markdown.render s; row [copy s]] in
  (* Resolve stored page IDs only in the view. A follow-up prompt must not
     gain access to page titles through the display cache. *)
  let display text =
    if not (String.contains text '[') then text else
    let cache = Render_inline.repo_cache repo in
    G.display ~lookup:(fun id ->
      match Hashtbl.find_opt cache.c_uuid_meta id with
      | Some meta when meta.is_page -> Some meta.title
      | _ -> None) text in
  let transcript () =
    list ~key:"messages" ~scroll_end_pin:true ~grow:1. ~min_height:0
      [column ~gap:20 ~padding_vertical:14
        [reactive (fun items ->
           column ~gap:18 (List.map (fun (m : G.message) ->
             match m.role with User -> question (display m.text) | Assistant -> answer (display m.text)) items))
           (Signal.value messages);
         reactive (function
           | None -> spacer []
           | Some prompt -> column ~gap:16
               [question (Ui_unicode.trim_js_whitespace prompt.D.text);
                if_ ~test:(reactive ((=) []) (Signal.value preview)) (hint (tr "chats/thinking"));
                keyed ~source:(reactive (List.mapi (fun i text -> i,text)) (Signal.value preview))
                  ~key:fst ~cmp:Int.compare
                  ~mount:(fun chunk ->
                    reactive ~equal:(fun (_, a) (_, b) -> a = b)
                      (fun (_, text) -> Chats_markdown.render text) chunk)])
           (Signal.value pending)]] in
  let account () =
    scroll ~grow:1. ~min_height:0
      [reactive (function
         | Signing_in | Signing_out -> waiting ()
         | _ -> column ~gap:12 ~padding_vertical:16
           [text ~font_size:"1.125rem" ~font_weight:600 ~value:(tr "chats/settings") [];
            login ();
            hint (tr "chats/api-info");
            hint (tr "chats/endpoint-label");
            Ui_components.form_input ~key:"endpoint" ~height:36 ~accessibility_identifier:(id "endpoint")
              ~label:(tr "chats/endpoint-label") ~text_signal:(Signal.value endpoint)
              ~on_input:(set endpoint) [];
            reactive (fun items -> column ~gap:4 (List.map (fun (m:C.model) ->
              button ~variant:(if get model = Some m then `secondary else `ghost)
                (C.key m.provider ^ m.slug) m.name (fun () -> choose m)) items)) (Signal.value connections);
            button ~icon:(`app "external-link") "usage" (tr "chats/usage") usage;
            reactive (function
              | None -> spacer []
              | Some (m:C.model) ->
                  button "signout" (if m.provider = C.ChatGPT then tr "chats/sign-out"
                    else I18n.t1 "chats/disconnect" (C.name m.provider))
                    (fun () -> if get phase = Idle then start Signing_out (C.run m.provider "signout" []))) ms;
            button "back" (tr "chats/back") (fun () -> set panel Chat)]) ps] in
  let file_url (f:C.file) = "data:" ^ f.mime ^ ";base64," ^ f.data in
  let is_image (f:C.file) = String.starts_with ~prefix:"image/" f.mime in
  let body = reactive (function
    | History items ->
        scroll ~grow:1. ~min_height:0
          [column ~gap:6 ~padding_vertical:16
            (text ~font_size:"1.125rem" ~font_weight:600 ~value:(tr "chats/history") [] ::
             if items = [] then [hint (tr "chats/empty")] else
             List.map (fun (t : G.thread) ->
               button ~icon:(`app "message") t.uuid t.title (fun () ->
                 open_thread t)) items)]
    | Preview file ->
        column ~grow:1. ~gap:12 ~main:`center ~cross:`center
          [text ~line_clamp:1 ~value:file.filename [];
           (if is_image file then image ~data_attrs:["data-chat-attachment", "true"] ~url:(file_url file) ~alt:file.filename
              ~max_width:640 ~max_height:360 ~min_height:100 []
            else hint (Printf.sprintf "%s, %.1f KB" file.mime (float file.size /. 1024.)));
           button "back" (tr "chats/back") (fun () -> set panel Chat)]
    | Access ->
        scroll ~grow:1. ~min_height:0
          [column ~gap:8 [button "access-back" (tr "chats/back") (fun () -> set panel Chat);
            H.access leaf_id (fun () -> set panel Chat)]]
    | Account -> account ()
    | Chat -> reactive ~equal:Bool.equal (function true -> welcome () | false -> transcript ())
        (Signal.map2 (fun items prompt -> items = [] && prompt = None)
           (Signal.value messages) (Signal.value pending))) (Signal.value panel) in
  let navigate = function
    | "ArrowUp" when get draft = "" || !recall <> None ->
        let index = Option.fold ~none:0 ~some:succ !recall in
        (match D.recall (get messages) index with
         | Some value -> recall := Some index; Runtime.signal_set draft value; true
         | None -> false)
    | "ArrowDown" when !recall <> None ->
        let previous = Option.get !recall - 1 in
        recall := (if previous < 0 then None else Some previous);
        Runtime.signal_set draft (if previous < 0 then "" else Option.get (D.recall (get messages) previous));
        true
    | _ -> false in
  Ui_services.dom_subscribe_field_key ~scope:ctx.ui_scope ~identifier:(id "draft")
    (fun key -> handle key || navigate key);
  let file_row =
    reactive (fun items citations ->
      let documents = List.mapi (fun index (note:D.citation) ->
        let key = string_of_int index in
        let label = "[[" ^ D.short 24 note.label ^ "]]" in
        row ~key:("note-" ^ key) ~gap:2 ~padding:3 ~corner_radius:10 ~cross:`center
          ~background:Ui_navigation.field_background
          [(match note.uuid with
            | Some uuid -> button ~icon:(`app "link") ("source-" ^ key) label
                (fun () -> Navigation.navigate_to_page uuid)
            | None -> hint label);
           chrome_icon ~key:("forget-" ^ key) ~icon:"x" ~label:(tr "chats/remove-note")
             ~accessibility_identifier:(id ("forget-" ^ key))
             (fun () -> set notes (List.filteri (fun i _ -> i <> index) (get notes)))]) citations in
      let attachments = List.mapi (fun index (file:C.file) ->
        let key = string_of_int index in
        let remove () = set files (List.filteri (fun i _ -> index <> i) (get files)) in
        let show () = set panel (Preview file) in
        let remove_key = "remove-" ^ key in
        let label = tr "chats/remove-file" and accessibility_identifier = id remove_key in
        if is_image file then
          overlay ~key ~width:64 ~height:46 ~corner_radius:7
            [column ~on_press_detail:(fun _ -> show ())
               [image ~data_attrs:["data-chat-attachment", "true"] ~width:64 ~height:46
                  ~url:(file_url file) ~corner_radius:7 ~loading:`lazy_ ~alt:file.filename []];
             align `top_trailing
               (Ui_components.icon_button ~key:remove_key ~label ~tooltip:label ~accessibility_identifier
                  ~variant:`outline ~size:`icon ~icon:(`app "x") ~width:24 ~height:24
                  ~min_width:24 ~min_height:24 ~padding:4 ~corner_radius:12 ~border_width:0
                  ~margin_right:2 ~margin_top:2 ~on_press:remove [])]
        else
          row ~key ~gap:2 ~padding:3 ~corner_radius:10 ~cross:`center
            ~background:Ui_navigation.field_background
            [button ~icon:(`app "file-text") ("file-" ^ key) (D.short 19 file.filename) show;
             chrome_icon ~key:remove_key ~icon:"x" ~label ~accessibility_identifier remove]) items in
      match documents @ attachments with
      | [] -> spacer []
      | children ->
          scroll ~key:"attachments" ~orientation:`horizontal ~height:52 ~min_width:0
            ~accessibility_identifier:(id "attachments")
            [row ~gap:6 ~cross:`center ~shrink:0. children])
      (Signal.value files) (Signal.value notes) in
  let drafts =
    reactive (fun held ->
      let entry index (item:D.t) =
        let key = "held-" ^ string_of_int index in
        let remove () = set paused (List.filteri (fun i _ -> i <> index) (get paused)) in
        let restore () =
          let previous = snapshot () in
          remove ();
          if previous <> D.empty then hold previous;
          edit item; close (); focus () in
        row ~key ~gap:4 ~cross:`center ~min_width:0
          [text ~white_space:`nowrap ~font_size:"0.8125rem" ~foreground:muted ~value:(tr "chats/paused") [];
           text ~grow:1. ~min_width:0 ~white_space:`nowrap ~text_overflow:`ellipsis ~overflow:`hidden ~value:item.text [];
           chrome_icon ~key:("edit-" ^ key) ~icon:"pencil" ~label:(tr "chats/edit")
             ~accessibility_identifier:(id ("edit-" ^ key))
             ~disabled_signal:(reactive (||) (Signal.value reading) (Signal.value resolving)) restore;
           chrome_icon ~key:("delete-" ^ key) ~icon:"x" ~label:(tr "chats/remove-draft")
             ~accessibility_identifier:(id ("delete-" ^ key)) remove] in
      match List.mapi entry held with
      | [] -> spacer []
      | rows -> scroll ~min_width:0 ~max_height:100 [column ~min_width:0 rows])
      (Signal.value paused) in
  let incompatible = Logseq_el.own ctx (Signal.map2 (fun m fs ->
    Option.exists (fun m -> not (List.for_all (D.supports m) fs)) m) ms (Signal.value files)) in
  let composer =
    let line_height = 20 and padding = 5 in
    let draft_height lines = lines * line_height + 2 * padding in
    let stopping = state false in
    let submit_draft () =
      if not (get resolving) then (close (); submit ()) in
    let circle ?disabled_signal name icon label action =
      Ui_components.icon_button ~key:name ~size:`icon ~variant:`default ~width:34 ~height:34
        ~min_width:34 ~max_width:34 ~min_height:34 ~max_height:34
        ~corner_radius:17 ~icon:(`app icon) ~label:(tr label) ~tooltip:(tr label)
        ~accessibility_identifier:(id name) ?disabled_signal ~on_press:action [] in
    let primary = reactive (function
      | Streaming ->
          circle "stop" "square" "chats/stop"
            (fun () ->
              set stopping true;
              ignore (Ui_effect.timeout ~scope:ctx.ui_scope 500 (fun () -> Runtime.signal_set stopping false));
              stop ())
      | Saving -> hint (tr "chats/saving")
      | Unsaved turn -> row [
          button "retry" (tr "chats/retry") (fun () -> save turn);
          chrome_icon ~key:"discard" ~accessibility_identifier:(id "discard")
            ~label:(tr "chats/discard") ~icon:"x" (fun () -> stop (); set problem "")]
      | _ ->
          circle "send" "arrow-up" "chats/send"
            ~disabled_signal:(reactive (fun d p blocked waiting cooldown ->
              Ui_unicode.trim_js_whitespace d = "" || p <> Idle || blocked || waiting || cooldown)
              (Signal.value draft) ps incompatible busy (Signal.value stopping))
            submit_draft) ps in
    column ~shrink:0.
      [drafts;
       picker;
       Ui_components.with_props [Ui_components.Prop.focus_within_border (Ui_theme.gray_token 9)]
       (column ~gap:5 ~padding:11 ~corner_radius:18 ~border_width:1 ~border_color:(Ui_theme.gray_token 6)
          ~background:Ui_theme.application_background
          [file_row;
           if_ ~test:incompatible (hint (tr "chats/unsupported"));
           if_ ~test:(Signal.value reading) (hint (tr "chats/reading"));
           Ui_components.with_props
             [Ui_components.Prop.focus_shadow "none";
              Ui_components.Prop.line_height (string_of_int line_height ^ "px")]
             (Ui_components.textarea ~key:"draft" ~accessibility_identifier:(id "draft")
               ~autofocus:true ~data_attrs:["data-search-keys","escape"] ~min_height:(draft_height 1) ~max_height:(draft_height 6)
               ~padding ~border_width:0 ~background:"transparent"
               ~placeholder:(reactive (function Streaming -> tr "chats/follow-up"
                 | _ -> tr "chats/prompt") ps) ~label:(tr "chats/prompt")
               ~text_signal:(Signal.value draft)
               ~on_input:(fun value ->
                 recall := None; set stopping false; on_text (get draft) value; set draft value)
               ~submit_on_enter:true ~submit_on_blur:false ~on_submit:(fun () -> if not (accept_reference ()) then submit_draft ()) []);
           row ~gap:4 ~cross:`center ~min_width:0
             [add; model_picker; spacer ~grow:1. [];
              if_ ~test:(reactive (fun p text -> p = Streaming && Ui_unicode.trim_js_whitespace text <> "")
                ps (Signal.value draft))
                (Ui_components.button ~key:"steer" ~variant:`ghost ~size:`sm ~text:(tr "chats/steer")
                   ~accessibility_identifier:(id "steer") ~padding_horizontal:5
                   ~disabled_signal:(reactive (||) busy incompatible) ~on_press:submit_draft []);
              primary]]);

       reactive (function
         | Some (m:C.model) when m.provider = C.ChatGPT && Platform.desktop ->
             let access_label () = Option.value (H.label leaf_id) ~default:(tr "agent-access/chat-access") in
             row ~height:32 ~margin_top:6 ~cross:`center
               [reactive (fun _ ->
                  let variant = if grant () = None then `ghost else `secondary in
                  let press () = if get phase = Idle then set panel Access in
                  match Layout_state.current () with
                  | Some st ->
                      Ui_components.button ~key:"access" ~accessibility_identifier:(id "access")
                        ~text:(reactive (fun _ _ -> access_label ())
                          (Layout_state.layout st) (Layout_state.generation st))
                        ~variant ~size:`sm ~corner_radius:9 ~on_press:press []
                  | None -> button ~variant "access" (access_label ()) press)
                  (Signal.value access_version)]
         | _ -> spacer []) ms] in
  let measure (bounds:frame) =
    let next = bounds.width >= 680. && bounds.height >= 510. in
    if get wide <> next then begin
      set wide next;
      if next && get messages = [] && get model <> None then refresh_recent ()
    end in
  frame (Some header)
    (column ~grow:1. ~min_height:0 ~min_width:0 ~padding_horizontal:18 ~margin_bottom:14
      ~on_frame:measure ~data_attrs:["data-chat-pane", string_of_int leaf_id]
      ~accessibility_identifier:(id "pane")
      [row ~grow:1. ~min_height:0 ~main:`center
        [column ~grow:1. ~min_height:0 ~min_width:0 ~max_width:720 ~gap:8
          [body;
           reactive (fun _ -> H.confirmation leaf_id) (Signal.value access_version);
           reactive (fun s -> if s = "" then spacer [] else
             text ~foreground:"hsl(var(--destructive))" ~font_size:"0.8125rem" ~value:s [])
             (Signal.value problem);
           if_ ~test:(reactive (fun m p phase ->
             p = Chat && (Option.is_some m || match phase with Unsaved _ | Saving -> true | _ -> false))
             ms (Signal.value panel) ps) composer;
           if_ ~test:(reactive (fun m items p prompt -> m = None && items <> [] && p = Chat && prompt = None)
              ms (Signal.value messages) (Signal.value panel) (Signal.value pending))
             (reactive (function Signing_in -> waiting () | _ -> login ()) ps)]]])


let view ~frame leaf_id _ =
  reactive ~equal:(fun a b -> a.Model.repo = b.Model.repo)
    (fun model -> match model.Model.repo with
      | Some repo -> scoped (fun ctx -> conversation leaf_id repo ctx ~frame)
      | None -> frame None (Panes.unavailable ()))
    (Runtime.model_signal ())
