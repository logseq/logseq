open Lui_elements
open Agent_access
open Agent_contract
module A = Agent_host

let tr = I18n.t
let hint value =
  text ~font_size:"0.8125rem" ~foreground:Ui_components.control_secondary ~value []

let truncate_title title =
  Ui_unicode.truncate_utf16 title (Ui_unicode.utf16_budget 38)

let pane_label layout id =
  match Layout_model.find_leaf id (Layout_model.active layout).root with
  | None -> I18n.t "agent-access/pane-missing"
  | Some leaf ->
      let title =
        Pane_content.payload_title (Pane_items.find_item leaf.leaf_id) leaf.payload
        |> truncate_title in
      let total = Layout_model.leaf_count layout in
      match Layout_model.column_index layout id with
      | Some index when total > 1 ->
          I18n.tf "agent-access/pane-position"
            [title; string_of_int (index + 1); string_of_int total]
      | _ -> title

let pane_name id =
  match !Layout_state.st_ref with
  | None -> I18n.t "agent-access/pane-missing"
  | Some st -> pane_label (Runtime.signal_get st.layout) id

let checkbox ~key ~label state =
  Ui_components.checkbox ~key ~accessibility_identifier:("agent-" ^ key)
    ~text:label ~label ~checked_signal:(Signal.value state) ~on_toggle:(Signal.set state) []

let action ?(variant=`ghost) ?disabled_signal key title on_press =
  Ui_components.button ~key ~variant ~size:`sm ~text:title
    ~accessibility_identifier:("agent-" ^ key) ?disabled_signal ~on_press []

let source_picker source =
  let st = A.layout_state () in
  reactive ~equal:(fun a b -> Layout_model.without_scrolls a = Layout_model.without_scrolls b)
    (fun layout ->
      let leaves = Layout_model.leaves (Layout_model.active layout).root in
      column ~gap:3 (List.map (fun (leaf : Layout_model.leaf) ->
        let key = "source-" ^ string_of_int leaf.leaf_id in
        Ui_components.button ~key ~accessibility_identifier:("agent-" ^ key)
          ~variant:`ghost ~size:`sm ~text_alignment:`start
          ~text:(reactive (fun _gen -> pane_label layout leaf.leaf_id) (Signal.value st.gen))
          ~icon_signal:(reactive (fun selected ->
            `app (if selected = Some leaf.leaf_id then "circle-check" else "circle"))
            (Signal.value source))
          ~selected_signal:(reactive (fun selected -> selected = Some leaf.leaf_id) (Signal.value source))
          ~on_press:(fun () -> Signal.set source (Some leaf.leaf_id)) []) leaves))
    (Signal.value st.layout)

let confirmation (s:A.session) (approval:A.approval) =
  let plan = approval.plan in
  let _,_,repo,_ = s.access.binding in
  scoped (fun ctx ->
    let details = Signal.state ctx.Lui_ui.ui_scheduler false in
    let identifier uuid = if_ ~test:(Signal.value details) (hint uuid) in
    let destination = match plan.destination with
      | None -> []
      | Some n -> [text ~white_space:`pre_wrap ~font_weight:550
                     ~value:(tr "agent-access/target" ^ " · " ^ n.title) [];
                   identifier n.uuid] in
    let edit (item:Agent_mutation.edit) =
      let before = match item.before with
        | Some old when old <> item.title ->
            [text ~white_space:`pre_wrap ~foreground:Ui_components.control_secondary
               ~value:(tr "agent-access/before" ^ " · " ^ old) []]
        | _ -> [] in
      column ~gap:2 ~margin_left:(item.depth * 12)
        (before @ [text ~white_space:`pre_wrap ~value:("•  " ^ item.title) []; identifier item.uuid]) in
    let label = match plan.operation with
      | "insert-blocks" when plan.name = "createTasks" -> "agent-access/create-tasks"
      | "insert-blocks" -> "agent-access/insert"
      | "move-blocks" -> "agent-access/move"
      | _ -> "agent-access/upsert" in
    column ~gap:6 ~padding:10 ~corner_radius:12 ~border_width:1 ~border_color:(Ui_theme.gray_token 6)
      [text ~font_weight:600 ~value:(tr label ^ " · " ^ Runtime.short_graph_name repo) [];
       hint (I18n.t1 "agent-access/revision" (string_of_int plan.revision));
       scroll ~height:124 [column ~gap:5 (destination @ List.map edit plan.edits)];
       row ~gap:6 [
         action ("details-" ^ s.id) (tr "agent-access/ids")
           (fun () -> Signal.set details (not (Runtime.signal_get details)));
         spacer ~grow:1. [];
         action ~variant:`outline ("deny-" ^ s.id) (tr "agent-access/deny") (fun () -> approval.decide Deny);
         action ~variant:`default ("approve-" ^ s.id) (tr "agent-access/approve") (fun () -> approval.decide Approve)]])

let view principal ~on_grant =
  let chat = principal <> Mcp in
  scoped (fun ctx ->
    let state value = Signal.state ctx.Lui_ui.ui_scheduler value in
    let source = state None and read = state false and navigate = state false in
    let graph = state false and whole = state false and write = state false in
    let once = state true and status = state "" in
    let rev = state 0 in
    let alive = ref true in
    Signal.on_dispose ctx.ui_scope (fun () -> alive := false);
    let update () = if !alive then Signal.set rev (Runtime.signal_get rev + 1) in
    A.observe ctx.ui_scope update;
    let issue () =
      try
        let source = Option.get (Runtime.signal_get source) in
        let document = Option.bind (find_pane (A.snapshot ()) source) (fun pane -> pane.document) in
        let root =
          match Runtime.signal_get graph, Runtime.signal_get whole, document with
          | true, false, Some uuid -> Subtree uuid
          | true, false, None -> reject Denied
          | _ -> Whole_graph in
        let permissions = List.filter_map (fun (enabled,p) ->
          if Runtime.signal_get enabled then Some p else None)
            [read,App_read; graph,Graph_read; navigate,Navigate] in
        let permissions = if Runtime.signal_get graph && Runtime.signal_get write
          then Graph_write :: permissions else permissions in
        if chat then List.iter A.revoke (A.for_caller principal);
        let session = A.start ~principal ~source ~permissions ~root
          ~once:(Runtime.signal_get once) in
        if chat then (A.notify (); on_grant ())
        else
        let token = A.expose session in
        let result = Subs_state.promise_of_task (Platform_native.clipboard_write_text token) in
        ignore (result |> Js.Promise.then_ (fun () ->
          if !alive then (Signal.set status (tr "agent-access/copied"); update (); Runtime.flush ());
          Js.Promise.resolve ())
          |> Js.Promise.catch (fun _ ->
            A.revoke session;
            if !alive then (Signal.set status (tr "agent-access/copy-error"); Runtime.flush ());
            Js.Promise.resolve ()))
      with Reject Denied ->
           Signal.set status (tr (if chat then "agent-access/chat-choose-document" else "agent-access/choose-document"))
         | Reject _ -> Signal.set status (tr "agent-access/unavailable") in
    let permission_label = function
      | App_read -> tr (if chat then "agent-access/chat-app-read" else "agent-access/app-read")
      | Graph_read -> tr (if chat then "agent-access/chat-graph-read" else "agent-access/graph-read")
      | Graph_write -> tr (if chat then "agent-access/chat-write" else "agent-access/write")
      | Navigate -> tr (if chat then "agent-access/chat-focus" else "agent-access/focus") in
    let subtree_key = if chat then "agent-access/chat-subtree" else "agent-access/subtree" in
    let grant_row (s : A.session) =
      let key = "revoke-" ^ s.id in
      let lifetime = if s.once then tr (if chat then "agent-access/chat-once" else "agent-access/single")
        else tr "agent-access/session" in
      column ~gap:3 ~padding_vertical:6
        [(match s.pending with None -> spacer [] | Some a -> confirmation s a);
         (match principal, s.access.source.document, !Layout_state.st_ref with
          | Mcp, Some uuid, _ ->
              let payload = if s.access.source.kind = "block" then Layout_model.Block uuid
                else Layout_model.Page uuid in
              let title = truncate_title (Pane_content.payload_title None payload) in
              text ~font_weight:550 ~value:(title ^ " · " ^ lifetime) []
          | Chats _, _, Some st ->
              text ~font_weight:550
                ~value:(reactive (fun layout _gen ->
                  pane_label layout s.access.source.id ^ " · " ^ lifetime)
                  (Signal.value st.layout) (Signal.value st.gen)) []
          | _ ->
              text ~font_weight:550 ~value:(pane_name s.access.source.id ^ " · " ^ lifetime) []);
         if allows s.access Graph_read then
           hint (tr (match s.access.root with Whole_graph -> "agent-access/graph-wide" | Subtree _ -> subtree_key))
         else spacer [];
         hint (String.concat " · " (List.map (if chat then permission_label else scope) s.access.permissions));
         action ~variant:`outline key (tr "agent-access/revoke")
           (fun () -> A.revoke s; Signal.set status "")] in
    let heading key =
      text ~font_size:"0.8125rem" ~font_weight:550 ~value:(tr key) [] in
    let chat_heading key = if chat then [heading key] else [] in
    column ~key:"agent-access" ~gap:8 ~padding_vertical:12 ~min_width:0
      ([text ~font_weight:600 ~value:(tr (if chat then "agent-access/chat-access" else "agent-access/access")) [];
        reactive (fun _ -> column ~gap:6 (List.map grant_row (A.for_caller principal))) (Signal.value rev)]
       @ (if chat then [heading "agent-access/chat-source"]
          else [hint (tr "agent-access/access-note"); heading "agent-access/source"])
       @ [(try source_picker source with Reject _ -> hint (tr "agent-access/unavailable"))]
       @ chat_heading "agent-access/chat-note"
       @ [checkbox ~key:"read" ~label:(permission_label App_read) read;
          checkbox ~key:"graph" ~label:(permission_label Graph_read) graph;
          if_ ~test:(Signal.value graph)
            (column ~margin_left:18 ~gap:4
              [checkbox ~key:"whole" ~label:(tr "agent-access/graph-wide") whole;
               if_ ~test:(reactive not (Signal.value whole)) (hint (tr subtree_key));
               checkbox ~key:"write" ~label:(permission_label Graph_write) write]);
          checkbox ~key:"navigate" ~label:(permission_label Navigate) navigate]
       @ (if chat then
            [if_ ~test:(reactive (fun nav app notes -> nav && not (app || notes))
               (Signal.value navigate) (Signal.value read) (Signal.value graph))
               (hint (tr "agent-access/chat-navigation-note"))]
          else [])
       @ chat_heading "agent-access/chat-duration"
       @ [checkbox ~key:"once" ~label:(tr (if chat then "agent-access/chat-once" else "agent-access/once")) once]
       @ (if chat then [if_ ~test:(reactive not (Signal.value once)) (hint (tr "agent-access/chat-session"))]
          else [])
       @ [action ~variant:`outline "issue" (tr (if chat then "agent-access/chat-grant" else "agent-access/copy"))
            ~disabled_signal:(reactive (fun id app notes -> id = None || not (app || notes))
              (Signal.value source) (Signal.value read) (Signal.value graph)) issue;
          (if chat then spacer [] else hint (tr "agent-access/token-note"));
          text ~font_size:"0.8125rem" ~value:(reactive Fun.id (Signal.value status)) []]))

let mcp_view () = view Mcp ~on_grant:ignore
