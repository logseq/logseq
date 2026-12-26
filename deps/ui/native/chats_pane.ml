open Lui_elements
open Promise_ext
module G = Chats_graph
module C = Chats_client

type panel = Chat | History of G.thread list | Account | Access
type phase = Idle | Loading | Signing_in | Signing_out | Streaming | Saving | Unsaved of G.turn

(* A tab switch unmounts the view. Retain only conversation data, never
   the view scope, an in-flight request or its access grant. *)
type conversation_state = {
  mutable draft : string;
  mutable thread : G.thread option;
  mutable messages : G.message list;
  mutable note : (string * string) option;
  mutable unsaved : G.turn option;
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
  Ui_unicode.truncate_utf16 (String.concat "\n" (List.rev titles)) 12000

let resume = function
  | Some (turn:G.turn) ->
      Some turn.question, [turn.answer], Unsaved turn, tr "chats/save-error"
  | None -> None, [], Idle, ""

let conversation leaf_id repo ctx ~frame =
  let state initial = Signal.state ctx.Lui_ui.ui_scheduler initial in
  let id suffix = Printf.sprintf "chats-%d-%s" leaf_id suffix in
  let alive = ref true and cancel = ref ignore in
  let current () = !alive && Runtime.repo () = repo && Core_plugins.enabled Chats (Runtime.model ()) in
  let saved = match Hashtbl.find_opt conversations (repo, leaf_id) with
    | Some saved -> saved
    | None ->
        let saved = {draft = ""; note = None; thread = None; messages = []; unsaved = None} in
        Hashtbl.add conversations (repo, leaf_id) saved;
        saved in
  let prompt, answer, status, error = resume saved.unsaved in
  let draft = state saved.draft and note = state saved.note and problem = state error in
  let thread = state saved.thread and messages = state saved.messages and pending = state prompt in
  let preview = state answer and panel = state Chat and phase = state status in
  let module Stream = Chats_markdown.Stream in
  let stream = Stream.create () and timer = ref None in
  let cancel_timer () =
    Option.iter Ui_services.timers_clear_timeout !timer;
    timer := None in
  let clear_stream () = cancel_timer (); Stream.reset stream in
  let publish () = cancel_timer (); set preview (Stream.snapshot stream) in
  let model = state (List.nth_opt !C.models 0) in
  let ps = Signal.value phase and ms = Signal.value model in
  let principal = Agent_access.Chats leaf_id in
  let grant () = List.nth_opt (Agent_host.for_caller principal) 0 in
  let access_version = state 0 in
  Agent_host.observe ctx.ui_scope (fun () ->
    if !alive then set access_version (get access_version + 1));
  let finish_turn () =
    Option.iter (fun (s:Agent_host.session) ->
      Agent_host.cancel_pending s;
      if s.once then Agent_host.revoke s) (grant ()) in
  let revoke () = List.iter Agent_host.revoke (Agent_host.for_caller principal) in
  let stop () =
    !cancel (); finish_turn ();
    Option.iter (set draft) (get pending);
    set pending None;
    saved.unsaved <- None;
    clear_stream ();
    set preview [];
    set phase Idle
  in
  Signal.on_dispose ctx.ui_scope (fun () ->
    alive := false;
    clear_stream ();
    saved.draft <- (match saved.unsaved with
      | Some _ -> get draft
      | None -> Option.value (get pending) ~default:(get draft));
    saved.thread <- get thread;
    saved.messages <- get messages;
    saved.note <- get note;
    !cancel ();
    revoke ());
  C.observe ctx.ui_scope (fun () ->
    if !C.models = [] then revoke ();
    if not (List.exists (fun m -> Some m = get model) !C.models)
    then set model (List.nth_opt !C.models 0));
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
    set draft ""; set note None; set problem "" in
  let history () =
    match get panel with
    | History _ -> set panel Chat
    | _ -> load (fun () -> G.history repo) (fun threads -> set panel (History threads)) in
  let active_unsaved (turn : G.turn) =
    match saved.unsaved with
    | Some active ->
        active.question_id = turn.question_id && active.answer_id = turn.answer_id
    | None -> false in
  let save (turn : G.turn) =
    (* A save may outlive this mount. Retain both stable block IDs until
       persistence is confirmed or the user discards the turn. *)
    saved.unsaved <- Some turn;
    set phase Saving;
    set problem "";
    run (fun () ->
      let* () = G.save repo ~current turn in
      (* Commit can win the race with a tab switch. Persistence is already
         confirmed here even when the mounted view is gone. A newer retry
         or turn owns the slot when the stable IDs no longer match. *)
      if active_unsaved turn then begin
        saved.unsaved <- None;
        if current () then begin
          set thread (Some turn.thread);
          set messages (get messages @ [{ G.role = User; text = turn.question };
                                         { G.role = Assistant; text = turn.answer }]);
          set pending None; set preview []; set draft ""; set note None;
          set phase Idle; Runtime.flush ()
        end
      end;
      Js.Promise.resolve ())
      (fun () ->
        if active_unsaved turn then begin
          set phase (Unsaved turn);
          set problem (tr "chats/save-error")
        end) in
  let receive event =
    if current () then match event with
    | C.Connected | C.Signed_out -> set phase Idle; set panel Chat
    | C.Error reason ->
        stop ();
        set problem (tr ("chats/" ^ reason))
    | C.Reset -> clear_stream (); set preview []
    | C.Delta delta ->
        if Stream.append stream delta then publish ()
        else if !timer = None then
          timer := Some (Ui_services.timers_timeout (fun () ->
            timer := None;
            if current () then (publish (); Runtime.flush ())) 300)
    | C.Complete answer ->
        finish_turn ();
        let question = Option.get (get pending) in
        clear_stream ();
        set preview [answer];
        save (G.turn (get thread) question answer) in
  let start task f =
    set problem ""; set phase task;
    cancel := f receive in
  let submit () =
    match get phase, get model, String.trim (get draft) with
    | Idle, Some m, question when question <> "" ->
        let text = match get note with
          | Some (_, notes) -> question ^ "\n\n" ^ G.quote_untrusted_notes notes
          | None -> question in
        let input = get messages @ [{ G.role = User; text }] in
        let bytes = List.fold_left (fun sum (msg : G.message) -> sum + String.length msg.text) 0 input in
        if bytes > 512 * 1024 then set problem (tr "chats/large")
        else (set pending (Some question); set draft ""; start Streaming (C.ask ~grant:(grant ()) ~model:m.slug input))
    | _ -> () in
  let header =
    row ~grow:1. ~cross:`center ~min_width:0 ~gap:2
      [ text ~grow:1. ~min_width:0 ~line_clamp:1 ~font_weight:550 ~font_size:"0.875rem"
          ~value:(reactive (function
            | Some (t : G.thread) -> t.title
            | None -> tr "settings.core-plugins/chats") (Signal.value thread)) []
      ; header_control "history" "history" "chats/history" history
      ; header_control "new" "square-plus" "chats/new" (fun () -> select None [])
      ; header_control "account" "dots" "chats/settings"
          (fun () -> set panel (if get panel = Account then Chat else Account))
      ] in
  let login () =
    column ~gap:12 ~cross:`center ~max_width:360
      [button ~variant:`default "signin" (tr "chats/sign-in") (fun () -> start Signing_in C.sign_in);
       hint (tr "chats/plan-info")] in
  let welcome () =
    column ~grow:1. ~min_height:0 ~gap:16 ~main:`center ~cross:`center ~padding_horizontal:18
      [icon ~name:(Icons.name_ref "messages") ~point_size:30 ~foreground:muted [];
       text ~font_size:"1.375rem" ~font_weight:600 ~value:(tr "chats/welcome") [];
       reactive (function
         | Some _ -> hint (tr "chats/storage")
         | None -> reactive (function
             | Signing_in -> column ~gap:10 ~cross:`center
                 [hint (tr "chats/waiting"); button "cancel" (tr "chats/cancel") stop]
             | _ -> login ()) ps) ms] in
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
      [column ~gap:12 ~padding_vertical:16
        [text ~font_size:"1.125rem" ~font_weight:600 ~value:"ChatGPT" [];
         hint (tr "chats/plan-info"); hint (tr "chats/storage");
         reactive (function
            | None -> spacer []
            | Some selected ->
                column ~gap:4 (List.map (fun (m : C.model) ->
                  button ~variant:(if selected = m then `secondary else `ghost) m.slug m.name
                    (fun () -> set model (Some m); set panel Chat)) !C.models)) ms;
         button ~icon:(`app "external-link") "usage" (tr "chats/usage")
           usage;
         if_ ~test:(reactive Option.is_some ms)
           (button "signout" (tr "chats/sign-out")
              (fun () -> if get phase = Idle then start Signing_out (C.run "signout" [])));
         button "back" (tr "chats/back") (fun () -> set panel Chat)]] in
  let body = reactive (function
    | History items ->
        scroll ~grow:1. ~min_height:0
          [column ~gap:6 ~padding_vertical:16
            (text ~font_size:"1.125rem" ~font_weight:600 ~value:(tr "chats/history") [] ::
             if items = [] then [hint (tr "chats/empty")] else
             List.map (fun (t : G.thread) ->
               button ~icon:(`app "message") t.uuid t.title (fun () ->
                 if get phase = Idle then load (fun () -> G.messages repo t) (select (Some t)))) items)]
    | Access ->
        scroll ~grow:1. ~min_height:0
          [column ~gap:8 [button "access-back" (tr "chats/back") (fun () -> set panel Chat);
            Agent_controls.view principal ~on_grant:(fun () -> set panel Chat)]]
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
      | Some (label, _) -> button ~icon:(`app "x") "remove" label (fun () -> set note None)
      | None ->
          reactive ~equal:(fun a b -> Option.equal (==) (source a) (source b))
            (fun m -> match source m with
              | None -> spacer []
              | Some p ->
                  chrome_icon ~key:"attach" ~icon:"paperclip"
                    ~label:(tr "chats/attach" ^ " · " ^ Model.navigation_title p)
                    ~accessibility_identifier:(id "attach")
                    (fun () -> set note (Some (Ui_unicode.truncate_utf16 (Model.navigation_title p) 18, attachment p))))
            (Runtime.model_signal ())) (Signal.value note) in
  let composer =
    column ~shrink:0. ~gap:4 ~min_height:166
      [Ui_components.with_props [Ui_components.Prop.focus_within_border (Ui_theme.gray_token 9)]
       (column ~gap:4 ~padding:9 ~corner_radius:18 ~border_width:1 ~border_color:(Ui_theme.gray_token 6)
      ~background:Ui_theme.application_background
      [Ui_components.with_props [Ui_components.Prop.focus_shadow "none"]
        (Ui_components.textarea ~key:"draft" ~accessibility_identifier:(id "draft")
         ~autofocus:true ~height:58 ~padding:6 ~border_width:0 ~background:"transparent"
         ~placeholder:(tr "chats/prompt") ~label:(tr "chats/prompt")
         ~text_signal:(Signal.value draft) ~on_input:(set draft)
         ~read_only_signal:(reactive ((<>) Idle) ps)
         ~submit_on_enter:true ~submit_on_blur:false ~on_submit:submit []);
       row ~gap:4 ~cross:`center
         [reactive (function
            | Idle -> attach
            | Streaming -> button ~icon:(`app "square") "stop" (tr "chats/stop") stop
            | Unsaved turn -> row
                [button "retry" (tr "chats/retry") (fun () -> save turn);
                 chrome_icon ~key:"discard" ~accessibility_identifier:(id "discard")
                   ~label:(tr "chats/discard") ~icon:"x" (fun () -> stop (); set problem "")]
            | _ -> hint (tr "chats/saving")) ps;
          spacer ~grow:1. [];
          reactive (function
            | Some (m : C.model) -> button ~icon:(`app "chevron-down") "model" m.name
                (fun () -> if get phase = Idle then set panel Account)
            | None -> spacer []) ms;
          Ui_components.icon_button ~size:`icon ~variant:`default ~width:32 ~height:32
            ~corner_radius:16 ~icon:(`app "arrow-up") ~label:(tr "chats/send")
            ~accessibility_identifier:(id "send")
            ~disabled_signal:(reactive (fun d p -> String.trim d = "" || p <> Idle) (Signal.value draft) ps)
            ~on_press:submit []]]);
       row ~height:48 ~min_height:48 ~margin_right:54 ~gap:6 ~cross:`center
         [reactive (fun _ ->
            let label = match grant () with
              | None -> tr "agent-access/access"
              | Some s -> Agent_controls.pane_name s.access.source.id in
            button ~variant:(if grant () = None then `ghost else `secondary)
              "access" label (fun () -> if get phase = Idle then set panel Access))
             (Signal.value access_version);
          button ~icon:(`app "external-link") "usage-footer" (tr "chats/usage") usage]] in
  frame (Some header)
    (column ~grow:1. ~min_height:0 ~min_width:0 ~padding_horizontal:18 ~margin_bottom:20 ~gap:8
      ~accessibility_identifier:(id "pane")
      [body;
       reactive (fun _ -> match grant () with
         | Some ({pending=Some approval; _} as s) -> Agent_controls.confirmation s approval
         | _ -> spacer []) (Signal.value access_version);
       reactive (fun s -> if s = "" then spacer [] else
         text ~foreground:"hsl(var(--destructive))" ~font_size:"0.8125rem" ~value:s [])
         (Signal.value problem);
       if_ ~test:(reactive (fun m p -> Option.is_some m && p = Chat) ms (Signal.value panel)) composer;
       if_ ~test:(reactive (fun m items p -> m = None && items <> [] && p = Chat)
          ms (Signal.value messages) (Signal.value panel))
         (reactive (function Signing_in -> button "cancel" (tr "chats/cancel") stop | _ -> login ()) ps)])

let view ~frame leaf_id _ =
  reactive ~equal:(fun a b -> a.Model.repo = b.Model.repo)
    (fun model -> match model.Model.repo with
      | Some repo -> scoped (fun ctx -> conversation leaf_id repo ctx ~frame)
      | None -> frame None (Pane_plugins.unavailable ()))
    (Runtime.model_signal ())
