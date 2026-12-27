open Lui_elements
open Promise_ext
module G = Chats_graph
module C = Chats_client
module H = Chats_host

type panel = Chat | History of G.thread list | Account | Access | Preview of C.file
type phase = Idle | Loading | Reading | Signing_in | Signing_out | Streaming | Saving | Unsaved of G.turn

(* A tab switch cancels the model request and revokes its grant. A local
   graph write can still complete, so the next mount observes the same result. *)
type conversation_state = {
  mutable draft : string;
  mutable files : C.file list;
  mutable model : C.model option;
  mutable thread : G.thread option;
  mutable messages : G.message list;
  mutable note : (string * string) option;
  mutable save : (G.turn * unit Js.Promise.t) option;
}

let conversations = Hashtbl.create 4

let reconcile repo layout =
  let module L = Layout_model in
  Hashtbl.filter_map_inplace (fun (graph, id) value ->
    let live (leaf : L.leaf) = leaf.leaf_id = id && leaf.payload = Core_plugins.chats in
    if Some graph = repo && List.exists (fun (w : L.workspace) ->
      List.exists live (L.workspace_leaves w) ||
      List.exists (fun (f : L.floating) -> live f.flo_leaf) w.floating) layout.L.workspaces
    then Some value else None) conversations

let observe_layout context ms layout =
  let chat_graph = Logseq_el.own context (Signal.cutoff ( = )
    (Logseq_el.own context (Signal.map (fun (m : Model.t) ->
       if Core_plugins.enabled Chats m then m.repo else None) ms))) in
  let chats = Signal.subscribe ~emit_initial:true
    (Logseq_el.own context (Signal.map2 (fun repo current -> repo, current)
       chat_graph (Signal.value layout.Layout_state.layout)))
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

let attachment (p : Model.page) =
  let rec blocks acc (b : Model.block) =
    List.fold_left blocks (b.block_title :: acc) b.block_children in
  let titles = List.fold_left blocks [Model.navigation_title p] p.page_blocks in
  Ui_unicode.truncate_utf16 ~preserve_graphemes:true (String.concat "\n" (List.rev titles)) (Ui_unicode.utf16_budget 12000)

let conversation leaf_id repo ctx ~frame =
  let state initial = Signal.state ctx.Lui_ui.ui_scheduler initial in
  let id suffix = Printf.sprintf "chats-%d-%s" leaf_id suffix in
  let alive = ref true and cancel = ref ignore in
  let current () = !alive && Runtime.repo () = repo && Core_plugins.enabled Chats (Runtime.model ()) in
  let saved = match Hashtbl.find_opt conversations (repo, leaf_id) with
    | Some saved -> saved
    | None ->
        let saved = {draft = ""; files = []; model = List.nth_opt !C.models 0; note = None; thread = None; messages = []; save = None} in
        Hashtbl.add conversations (repo, leaf_id) saved;
        saved in
  let files = state saved.files and wide = state false and recent = state [] in
  saved.files <- [];
  let endpoint = state (Option.value ~default:"http://localhost:11434"
    (Platform.local_storage_get "chats.ollama")) in
  let connections = state !C.models in
  let draft = state saved.draft and note = state saved.note and problem = state "" in
  let thread = state saved.thread and messages = state saved.messages and pending = state None in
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
  let grant () = H.grant leaf_id in
  let access_version = state 0 in
  H.observe ctx.ui_scope (fun () ->
    if !alive then set access_version (get access_version + 1));
  let finish_turn () = H.finish leaf_id in
  let revoke () = H.revoke leaf_id in
  let choose (m:C.model) =
    if m.provider <> C.ChatGPT then revoke ();
    set model (Some m); set panel Chat; set problem "" in
  let stop () =
    !cancel (); finish_turn ();
    Option.iter (set draft) (get pending);
    set pending None;
    saved.save <- None;
    clear_stream ();
    set preview [];
    set phase Idle
  in
  Signal.on_dispose ctx.ui_scope (fun () ->
    alive := false;
    clear_stream ();
    saved.draft <- (match saved.save with
      | Some _ -> get draft
      | None -> Option.value (get pending) ~default:(get draft));
    saved.thread <- get thread;
    saved.messages <- get messages;
    saved.note <- get note;
    saved.files <- get files;
    saved.model <- get model;
    !cancel ();
    revoke ());
  C.observe ctx.ui_scope (fun () ->
    set connections !C.models;
    if Option.exists (fun m -> not (List.mem m !C.models)) (get model)
    then (revoke (); set model None));
  let button ?(variant=`ghost) ?icon name label on_press =
    Ui_components.button ~key:name ~accessibility_identifier:(id name)
      ~text:label ?icon ~variant ~size:`sm ~corner_radius:9 ~on_press [] in
  let header_control name icon label action =
    chrome_icon ~key:name ~icon ~label:(tr label)
      ~accessibility_identifier:(id name) ~disabled_signal:(reactive ((<>) Idle) ps) action in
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
  let select thread' items =
    set thread thread'; set messages items; set panel Chat;
    set draft ""; set note None; set files []; set problem "" in
  let open_thread t =
    if get phase = Idle then load (fun () -> G.messages repo t) (select (Some t)) in
  let refresh_recent () =
    run (fun () ->
      let* threads = G.history repo in
      if current () then (set recent (List.take 3 threads); Runtime.flush ());
      Js.Promise.resolve ()) (fun () -> set problem (tr "chats/read-error")) in
  let history () =
    match get panel with
    | History _ -> set panel Chat
    | _ -> load (fun () -> G.history repo) (fun threads -> set panel (History threads)) in
  let observe_save ((turn : G.turn), result) =
    set pending (Some turn.question);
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
        set pending None; set preview []; set draft ""; set note None; set files [];
        set phase Idle; Runtime.flush ()
      end;
      Js.Promise.resolve ())
      (fun () ->
        set phase (Unsaved turn);
        set problem (tr "chats/save-error")) in
  let save turn =
    let attempt = turn, G.save repo ~current turn in
    saved.save <- Some attempt;
    observe_save attempt in
  Option.iter observe_save saved.save;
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
    | C.Complete answer ->
        finish_turn ();
        let question = Option.get (get pending) in
        clear_stream ();
        save (G.turn ~provider:(C.name (Option.get (get model)).provider) (get thread) question answer) in
  let start task f =
    set problem ""; set phase task;
    cancel := f receive in
  let supports (m:C.model) (file:C.file) =
    match file.mime with "text/plain" -> true | "application/pdf" -> m.pdf | _ -> m.vision in
  let compatible m = List.for_all (supports m) (get files) in
  let submit () =
    match get phase, get model, Ui_unicode.trim_js_whitespace (get draft) with
    | Idle, Some m, question when question <> "" && compatible m ->
        let text = match get note with
          | Some (_, notes) -> question ^ "\n\n" ^ G.quote_untrusted_notes notes
          | None -> question in
        let input = get messages @ [{ G.role = User; text }] in
        if not (C.text_fits input (get files)) then set problem (tr "chats/text-large")
        else begin
          set pending (Some question);
          set draft "";
          start Streaming (C.ask ~grant:(grant ()) ~model:m ~files:(get files) input)
        end
    | _ -> () in
  let queued = Queue.create () in
  let rec read_next () =
    match Queue.take_opt queued with
    | None -> set phase Idle; Runtime.flush ()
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
      else if size > 10485760. || List.length selected + List.length (get files) > 8 then fail "chats/file-large"
      else begin
        set phase Reading;
        let read (f:Ui_services.file) =
          Ui_task.bind (f.file_binary ()) (fun payload ->
            let size = String.length payload in
            if size = 0 || float size <> f.file_size then Ui_task.reject (Failure "Invalid file size")
            else Ui_task.resolve {C.filename=f.file_name; mime=mime f; data=H.base64 payload; size}) in
        let task = Ui_task.all (Array.map read (Array.of_list selected)) in
        ignore (Ui_task.catch (Ui_task.bind task (fun items ->
          if current () then begin
            let combined = get files @ Array.to_list items in
            if C.text_fits (get messages) combined then set files combined
            else set problem (tr "chats/text-large");
            read_next ()
          end;
          Ui_task.resolve ())) (fun _ -> fail "chats/file-invalid"; Ui_task.resolve ()))
      end in
  let attach_files selected =
    if current () && get model <> None && get panel = Chat && selected <> [] then
      match get phase with
      | Idle -> set problem ""; Queue.add selected queued; read_next ()
      | Reading -> Queue.add selected queued
      | _ -> () in
  H.listen ctx.ui_scope leaf_id attach_files;
  let pick () = Ui_services.files_pick_files ~multiple:true
      ~accept:".png,.jpg,.jpeg,.webp,.gif,.pdf,.txt,.md,.markdown,.org,.json,.csv,.tsv,.log" attach_files in
  let header =
    row ~grow:1. ~cross:`center ~min_width:0 ~gap:2
      [ text ~grow:1. ~min_width:0 ~line_clamp:1 ~font_weight:550 ~font_size:"0.875rem"
          ~value:(reactive (function
            | Some (t : G.thread) -> t.title
            | None -> tr "settings.core-plugins/chats") (Signal.value thread)) []
      ; header_control "history" "history" "chats/history" history
      ; header_control "new" "square-plus" "chats/new" (fun () -> select None []; if get wide then refresh_recent ())
      ; header_control "account" "dots" "chats/settings"
          (fun () -> set panel (if get panel = Account then Chat else Account))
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
  let transcript () =
    list ~key:"messages" ~scroll_end_pin:true ~grow:1. ~min_height:0
      [column ~gap:20 ~padding_vertical:14
        [reactive (fun items ->
           column ~gap:18 (List.map (fun (m : G.message) ->
             match m.role with User -> question m.text | Assistant -> answer m.text) items))
           (Signal.value messages);
         reactive (function
           | None -> spacer []
           | Some prompt -> column ~gap:16
               [question prompt;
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
  let source (m : Model.t) =
    match m.route, m.route_page with
    | (Home | Journals), None -> None
    | _, page -> page in
  let attach =
    reactive (function
      | Some _ -> spacer []
      | None ->
          reactive ~equal:(fun a b -> Option.equal (==) (source a) (source b))
            (fun m -> match source m with
              | None -> spacer []
              | Some p ->
                  chrome_icon ~key:"attach" ~icon:"paperclip"
                    ~label:(tr "chats/attach" ^ {js| · |js} ^ Model.navigation_title p)
                    ~accessibility_identifier:(id "attach")
                    (fun () -> set note (Some (Ui_unicode.truncate_utf16 ~preserve_graphemes:true (Model.navigation_title p) (Ui_unicode.utf16_budget 18), attachment p))))
            (Runtime.model_signal ())) (Signal.value note) in
  let disabled_signal = Logseq_el.own ctx (Signal.map ((<>) Idle) ps) in
  let file_row =
    reactive (fun items ->
      row ~gap:6 ~flex_wrap:`wrap (List.mapi (fun index (file:C.file) ->
        let key = string_of_int index in
        let remove () = if get phase = Idle then
          set files (List.filteri (fun i _ -> index <> i) (get files)) in
        let show () = if get phase = Idle then set panel (Preview file) in
        let remove_key = "remove-" ^ key in
        let label = tr "chats/remove-file" and accessibility_identifier = id remove_key in
        if is_image file then
          overlay ~key ~width:64 ~height:46 ~corner_radius:7
            [column ~on_press_detail:(fun _ -> show ())
               [image ~data_attrs:["data-chat-attachment", "true"] ~width:64 ~height:46
                  ~url:(file_url file) ~corner_radius:7 ~loading:`lazy_ ~alt:file.filename []];
             align `top_trailing
               (Ui_components.icon_button ~key:remove_key ~label ~tooltip:label ~accessibility_identifier
                  ~variant:`outline ~size:`icon ~icon:(`app "x") ~width:20 ~height:20
                  ~min_width:20 ~min_height:20 ~padding:3 ~corner_radius:10 ~border_width:0
                  ~margin_right:2 ~margin_top:2 ~disabled_signal ~on_press:remove [])]
        else
          row ~key ~gap:2 ~padding:3 ~corner_radius:10 ~cross:`center
            ~background:Ui_navigation.field_background
            [button ~icon:(`app "file-text") ("file-" ^ key)
               (Ui_unicode.truncate_utf16 ~preserve_graphemes:true file.filename (Ui_unicode.utf16_budget 19)) show;
             chrome_icon ~key:remove_key ~icon:"x" ~label ~disabled_signal
               ~accessibility_identifier remove]) items))
      (Signal.value files) in
  let incompatible = Logseq_el.own ctx (Signal.map2 (fun m fs ->
    Option.exists (fun m -> not (List.for_all (supports m) fs)) m) ms (Signal.value files)) in
  let model_picker =
    reactive (fun selected choices -> match selected with
      | None -> spacer []
      | Some (m:C.model) ->
          let items = List.map (fun (item:C.model) ->
            Ui_components.dropdown_menu_item ~key:(C.key item.provider ^ item.slug)
              ~text:(item.name ^ (if item.provider = C.Ollama then {js| · Ollama|js} else ""))
              ~checked:(item = m) ~selection_placement:`leading
              ~on_press:(fun _ -> choose item) []) choices in
          box ~max_width:200 [menu_trigger ~key:"model" ~foreground:muted ~accessibility_identifier:(id "model")
            ~label:m.name ~text:(Ui_unicode.truncate_utf16 ~preserve_graphemes:true m.name (Ui_unicode.utf16_budget 19))
            ~icon:(`app "chevron-down") ~disabled_signal:(reactive ((<>) Idle) ps)
            (Ui_components.dropdown_menu ~min_width:215
              (items @ [Ui_components.dropdown_menu_item ~key:"account" ~text:(tr "chats/settings")
                ~icon:(`app "settings") ~on_press:(fun _ -> set panel Account) []]))])
      ms (Signal.value connections) in
  let composer =
    let line_height = 20 and padding = 5 in
    let draft_height lines = lines * line_height + 2 * padding in
    column ~shrink:0.
      [Ui_components.with_props [Ui_components.Prop.focus_within_border (Ui_theme.gray_token 9)]
       (column ~gap:5 ~padding:11 ~corner_radius:18 ~border_width:1 ~border_color:(Ui_theme.gray_token 6)
          ~background:Ui_theme.application_background
          [reactive (function
              | Some (label, _) -> row [button ~icon:(`app "x") "remove" label
                  (fun () -> if get phase = Idle then set note None)]
              | None -> spacer []) (Signal.value note);
           file_row;
           if_ ~test:incompatible (hint (tr "chats/unsupported"));
           Ui_components.with_props
             [Ui_components.Prop.focus_shadow "none";
              Ui_components.Prop.line_height (string_of_int line_height ^ "px")]
             (Ui_components.textarea ~key:"draft" ~accessibility_identifier:(id "draft")
               ~autofocus:true ~min_height:(draft_height 1) ~max_height:(draft_height 6)
               ~padding ~border_width:0 ~background:"transparent"
               ~placeholder:(tr "chats/prompt") ~label:(tr "chats/prompt")
               ~text_signal:(Signal.value draft) ~on_input:(set draft)
               ~read_only:(reactive (function Idle | Reading -> false | _ -> true) ps)
               ~submit_on_enter:true ~submit_on_blur:false ~on_submit:submit []);
           row ~gap:4 ~cross:`center
             [reactive (function
               | Idle -> row ~cross:`center
                   [chrome_icon ~key:"files" ~icon:"plus" ~label:(tr "chats/files")
                      ~accessibility_identifier:(id "files") pick; attach]
               | Streaming -> button ~icon:(`app "square") "stop" (tr "chats/stop") stop
               | Unsaved turn -> row
                   [button "retry" (tr "chats/retry") (fun () -> save turn);
                    chrome_icon ~key:"discard" ~accessibility_identifier:(id "discard")
                      ~label:(tr "chats/discard") ~icon:"x" (fun () -> stop (); set problem "")]
               | Reading -> hint (tr "chats/reading")
               | _ -> hint (tr "chats/saving")) ps;
              model_picker; spacer ~grow:1. [];
              Ui_components.icon_button ~size:`icon ~variant:`default ~width:34 ~height:34
                ~min_width:34 ~max_width:34 ~min_height:34 ~max_height:34
                ~corner_radius:17 ~icon:(`app "arrow-up") ~label:(tr "chats/send")
                ~accessibility_identifier:(id "send")
                ~disabled_signal:(reactive (fun d p blocked -> Ui_unicode.trim_js_whitespace d = "" || p <> Idle || blocked)
                  (Signal.value draft) ps incompatible)
                ~on_press:submit []]]);
       reactive (function
         | Some (m:C.model) when m.provider = C.ChatGPT && Platform.desktop ->
             row ~height:32 ~margin_top:6 ~cross:`center
               [reactive (fun _ ->
                  let label = Option.value (H.label leaf_id) ~default:(tr "agent-access/access") in
                  button ~variant:(if grant () = None then `ghost else `secondary)
                    "access" label (fun () -> if get phase = Idle then set panel Access))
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
      | None -> frame None (Pane_plugins.unavailable ()))
    (Runtime.model_signal ())
