open Promise_ext
open Lui_elements

module I = I18n
module Ops = Outliner_ops
module P = Ui_components.Prop

type area_st =
  { targets_open : bool
  ; editing : (string * string) option
  ; target_titles : (string * string) list option
  }

let area_slot : area_st Signal.state_slot = Signal.state_slot "comments-area"
let draft_slot : string Signal.state_slot = Signal.state_slot "comment-draft"
let saving_slot : string option Signal.state_slot = Signal.state_slot "comment-saving"
let activation_slot : string Signal.state_slot = Signal.state_slot "comment-activation"
let session_slot : (string * Editor_state.draft_owner * bool ref) option Signal.state_slot =
  Signal.state_slot "comment-session"
let reply_open_slot : string option Signal.state_slot = Signal.state_slot "comment-reply-open"

let draft_key uuid = "comments-" ^ uuid ^ "-draft"
let load_draft uuid = Option.value (Ui_services.storage_get (draft_key uuid)) ~default:""
let save_draft uuid value = Ui_services.storage_set (draft_key uuid) value

let update st f = Runtime.signal_set st (f (Runtime.signal_get st))
let typography size weight el =
  Ui_components.with_props [ P.font_size size; P.font_weight weight ] el

let secondary = "var(--ls-secondary-text-color)"
let primary = "var(--ls-primary-text-color)"
let surface = "var(--ls-primary-background-color)"
let divider = "var(--lx-gray-04-alpha, var(--rx-gray-04-alpha))"
let accent = "var(--ls-link-text-color)"

let comments_of (block : Model.block) =
  List.filter (Comments_ops.is_comment ~parent:block) block.block_children

let collapsed_label (block : Model.block) =
  let comments = comments_of block in
  let latest = List.fold_left (fun latest (comment : Model.block) ->
    match latest with
    | None -> Some comment
    | Some previous ->
        if Option.value comment.block_created_at ~default:0.
           >= Option.value previous.Model.block_created_at ~default:0.
        then Some comment else latest) None comments in
  let author = Option.bind latest (fun c ->
    Option.bind c.Model.block_created_by (fun a -> a.Model.author_name)) in
  I.tf (if List.length comments = 1 then "block.comments/collapsed-summary-one"
        else "block.comments/collapsed-summary-many")
    [string_of_int (List.length comments); Option.value author ~default:""]

let fetch_target_titles ids =
  match (Runtime.model ()).Model.repo with
  | None -> Js.Promise.resolve []
  | Some repo ->
  let* wire = Runtime.invoke2 "thread-api/get-blocks" (Wire.String repo)
      (Wire.Array (List.map (fun id -> Wire.Map
        [ Wire.String "id", Wire.Int id
        ; Wire.String "opts", Wire.Map [Wire.String "children?", Wire.Bool false] ]) ids)) in
  Js.Promise.resolve (List.filter_map (fun pair ->
    match Wire.map_get pair "block" with
    | Some block when (match Wire.get block "logseq.property/deleted-at" with
        | None | Some Wire.Nil -> true | _ -> false) ->
        (match Wire.map_get_uuid block "block/uuid", Wire.map_get_string block "block/title" with
         | Some uuid, Some title -> Some (uuid, title)
         | _ -> None)
    | _ -> None) (Wire.elems wire))

type reaction_refresh_entry =
  { reaction_refresh_id : int
  ; reaction_refresh_load : unit -> unit
  ; reaction_refresh_detailed : bool ref
  }

let reaction_refreshes : ((string * string), reaction_refresh_entry list) Hashtbl.t =
  Hashtbl.create 16
let reaction_dirty : (string * string, unit) Hashtbl.t = Hashtbl.create 16

(* Latest snapshot result per target and current user. Page-tree data can
   lag a local toggle across a virtual-list remount, so a freshly remounted
   row starts from this value instead of the stale block summary. The user is
   part of the key because the summary includes ownership state. *)
let reaction_cache :
  ((string * string option * string), (string * int * bool * string list) list) Hashtbl.t =
  Hashtbl.create 16

let reaction_cache_key repo uuid = (repo, Rtc_flows.user_uuid (), uuid)

let reaction_refresh_seq = ref 0
let reaction_sync_started = ref false

let refresh_reaction_entries ?(skip_detailed = false) repo uuid =
  Option.iter
    (List.iter (fun entry ->
       if not (skip_detailed && !(entry.reaction_refresh_detailed)) then
         entry.reaction_refresh_load ()))
    (Hashtbl.find_opt reaction_refreshes (repo, uuid))

let reaction_target_uuid key =
  match Wire.elems key with
  | [ Wire.Keyword "reactions"; Wire.Uuid uuid ] -> Some uuid
  | _ -> None

(* One shared reaction watcher replaces a sync subscription for every
   virtualized row. Rows register only their refresh callback; the first
   actual reaction load installs the detailed per-row watch. Reaction
   transactions emit target-specific keys; an empty affected list is the
   generic conservative fallback used by ordinary edit operations, so it
   must not fan out into one snapshot request per visible row. *)
let ensure_reaction_sync () =
  if not !reaction_sync_started then begin
    reaction_sync_started := true;
    ignore
      (Runtime.on_sync
         ~watch:{ Subs_state.w_all = false; w_tags = [ "reactions" ]; w_keys = [] }
         (fun affected ->
            let repo = Runtime.repo () in
            if affected <> [] then
              List.iter
                (fun key ->
                   match reaction_target_uuid key with
                   | Some uuid ->
                       Hashtbl.replace reaction_dirty (repo, uuid) ();
                       refresh_reaction_entries ~skip_detailed:true repo uuid
                   | None -> ())
                affected))
  end

let toggle_reaction uuid emoji =
  let repo = Runtime.repo () in
  let user = match Rtc_flows.user_uuid () with
    | Some uuid -> Wire.Uuid uuid | None -> Wire.Nil in
  ignore (let* () = Ops.apply_and_refresh
    [ Ops.op "toggle-reaction" [ Wire.Uuid uuid; Wire.String emoji; user ] ] in
    refresh_reaction_entries repo uuid;
    Js.Promise.resolve ())

let open_reaction_picker uuid button_id =
  Option.iter (fun anchor ->
    ignore (Icon_picker.open_picker_with_opts ~anchor ~del:false
      ~opts:{ Icon_picker.emoji_only = true; sub = false }
      ~on_chosen:(function Icon_picker.Emoji emoji -> toggle_reaction uuid emoji | _ -> ())))
    (Ui_services.dom_by_id button_id)

let reaction_summary wire =
  List.map (fun row ->
    let emoji = Option.get (Wire.map_get_string row "emoji-id") in
    let count = Option.get (Wire.map_get_int row "count") in
    let selected = match Wire.get row "reacted-by-me?" with
      | Some (Wire.Bool selected) -> selected
      | _ -> invalid_arg "Invalid reaction ownership" in
    let names = match Wire.get row "usernames" with
      | Some Wire.Nil -> []
      | Some (Wire.Array names) -> List.map (fun name -> Option.get (Wire.as_string name)) names
      | _ -> invalid_arg "Invalid reaction usernames" in
    emoji, count, selected, names) (Wire.elems wire)

let reaction_summary_of_block (block : Model.block) =
  let current_user = Rtc_flows.user_uuid () in
  block.Model.block_reactions
  |> List.sort (fun (emoji_a, count_a) (emoji_b, count_b) ->
       match compare count_b count_a with
       | 0 -> String.compare emoji_a emoji_b
       | order -> order)
  |> List.map (fun (emoji, count) ->
       let reactions_users =
         List.filter_map
           (fun (reaction_emoji, author) ->
              if reaction_emoji = emoji then Some author else None)
           block.Model.block_reaction_users
       in
       let selected =
         List.exists
           (fun author ->
              match current_user, author with
              | Some current, Some author -> author.Model.author_uuid = Some current
              | None, None -> true
              | _ -> false)
           reactions_users
       in
       let names =
         List.filter_map
           (fun author -> Option.bind author (fun a -> a.Model.author_name))
           reactions_users
       in
       emoji, count, selected, names)

let reaction_badges uuid reactions =
  match reactions with
  | [] -> Logseq_el.fragment []
  | _ ->
      row ~key:("rx-" ^ uuid) ~style_class:"ls-block-reactions"
        ~cross:`center ~flex_wrap:`wrap ~gap:2 ~margin_top:4
        (List.map (fun (emoji, count, selected, names) ->
          Ui_components.button ~text:"" ~key:("rxb-" ^ uuid ^ "-" ^ emoji)
            ~variant:`ghost ~height:24 ~padding_horizontal:8 ~padding_vertical:0
            ~corner_radius:999 ~selected
            ~background:(if selected then "hsl(var(--accent) / 0.1)" else "transparent")
            ~label:(emoji ^ " " ^ string_of_int count)
            ~tooltip:(String.concat ", " (List.sort_uniq String.compare names))
            ~on_press:(fun _ -> if not (Ui_services.env_publishing ()) then toggle_reaction uuid emoji)
            [ Ui_components.with_props
                [ Ui_components.Prop.font_size "0.875rem"
                ; Ui_components.Prop.line_height "1" ]
                (row ~width:14 ~height:14 ~cross:`center ~main:`center
                   [ Logseq_emoji.el ~name:emoji () ])
            ; typography "0.75rem" 400 (text ~value:(string_of_int count) []) ])
          reactions
         @ if Ui_services.env_publishing () then [] else
           [ Ui_components.icon_button ~variant:`ghost ~height:24 ~width:24 ~padding:0
               ~accessibility_identifier:("rx-add-" ^ uuid)
               ~label:(I.t "command.editor/add-reaction") ~icon:(`app "plus")
               ~on_press:(fun _ -> open_reaction_picker uuid ("rx-add-" ^ uuid)) [] ])

let pending_reactions : (string * (Wire.t * (Wire.t -> unit))) list ref = ref []
let reactions_flush_scheduled = ref false

let flush_pending_reactions () =
  reactions_flush_scheduled := false;
  let queued = List.rev !pending_reactions in
  pending_reactions := [];
  let by_repo = Hashtbl.create 2 in
  List.iter
    (fun (repo, item) ->
      let prev = Option.value (Hashtbl.find_opt by_repo repo) ~default:[] in
      Hashtbl.replace by_repo repo (item :: prev))
    queued;
  Hashtbl.iter
    (fun repo items ->
      let grouped = Hashtbl.create 16 in
      let order = ref [] in
      List.iter
        (fun (key, deliver) ->
          match Hashtbl.find_opt grouped key with
          | Some delivers -> Hashtbl.replace grouped key (deliver :: delivers)
          | None ->
              Hashtbl.add grouped key [ deliver ];
              order := key :: !order)
        (List.rev items);
      let rec send_batches = function
        | [] -> ()
        | keys ->
            let batch = List.take 25 keys in
            let rest = List.drop 25 keys in
            Views_db.snapshots ~repo batch ~f:(fun snapshot ->
                List.iter
                  (fun key ->
                    List.iter
                      (fun deliver -> deliver snapshot)
                      (List.rev (Option.value (Hashtbl.find_opt grouped key) ~default:[])))
                  batch);
            send_batches rest
      in
      send_batches (List.rev !order))
    by_repo

let queue_reaction_snapshot ~repo key deliver =
  pending_reactions := (repo, (key, deliver)) :: !pending_reactions;
  if not !reactions_flush_scheduled then begin
    reactions_flush_scheduled := true;
    ignore (Ui_task.bind (Ui_task.resolve ()) (fun () ->
      flush_pending_reactions ();
      Ui_task.resolve ()))
  end

let reactions_el ?(initial_reactions = []) ?(load_initially = false) uuid : t =
 Lui_elements.custom (fun ctx parent ->
  if uuid = "" || (Runtime.model ()).Model.repo = None then
    Lui_elements.mount ctx ?parent Logseq_el.nothing
  else
  let repo = Runtime.repo () in
  let initial =
    Option.value
      (Hashtbl.find_opt reaction_cache (reaction_cache_key repo uuid))
      ~default:initial_reactions
  in
  let state = Signal.state ctx.Lui_ui.ui_scheduler initial in
  let alive = ref true and generation = ref 0 in
  let subscription = ref None in
  let detailed = ref false in
  let rec load () =
    if !alive && Runtime.repo () = repo then begin
      ensure_subscription ();
      incr generation;
      let token = !generation in
      let user = match Rtc_flows.user_uuid () with Some id -> Wire.Uuid id | None -> Wire.Nil in
      let key = Wire.Array [Wire.kw "block-reactions"; Wire.Uuid uuid; user] in
      queue_reaction_snapshot ~repo key (fun snapshot ->
        if !alive && token = !generation && Runtime.repo () = repo then
          Option.iter (fun value ->
            let keys, all = Views_wire.snapshot_slot_watch snapshot key in
            Subs_state.set_watch (Option.get !subscription)
              { Subs_state.w_all = all; w_tags = []; w_keys = keys };
            Hashtbl.remove reaction_dirty (repo, uuid);
            let reactions = reaction_summary value in
            Hashtbl.replace reaction_cache (reaction_cache_key repo uuid) reactions;
            Runtime.signal_set state reactions)
            (Views_db.snapshot_value snapshot key))
    end
  and ensure_subscription () =
    match !subscription with
    | Some _ -> ()
    | None ->
        detailed := true;
        subscription :=
          Some
            (Runtime.on_sync
               ~watch:{ Subs_state.w_all = false; w_tags = [];
                 w_keys = [Subs_state.watch_key_uuid "reactions" uuid] }
               (fun _ -> load ()))
  in
  ensure_reaction_sync ();
  let id = !reaction_refresh_seq in
  incr reaction_refresh_seq;
  let registry_key = repo, uuid in
  let entry =
    { reaction_refresh_id = id; reaction_refresh_load = load
    ; reaction_refresh_detailed = detailed }
  in
  let previous = Option.value (Hashtbl.find_opt reaction_refreshes registry_key) ~default:[] in
  Hashtbl.replace reaction_refreshes registry_key (entry :: previous);
  Signal.on_dispose ctx.ui_scope (fun () ->
    alive := false;
    Option.iter Runtime.off_sync !subscription;
    let remaining = List.filter (fun other -> other.reaction_refresh_id <> id)
      (Hashtbl.find reaction_refreshes registry_key) in
    if remaining = [] then Hashtbl.remove reaction_refreshes registry_key
    else Hashtbl.replace reaction_refreshes registry_key remaining);
  if load_initially || Hashtbl.mem reaction_dirty registry_key then load ();
  Lui_elements.mount ctx ?parent (reactive (reaction_badges uuid) (Signal.value state)))

(* Draft ownership survives worker-driven render remounts. *)
let editor_box ?area_uuid ?comment_uuid ~scope ~activation ~current_activation ~asset_target ~initial
    ?on_cancel ?(show_cancel = true) ~on_saved ?placeholder prepare : t =
 Lui_elements.scoped (fun ctx ->
  let draft = Signal.state_at ctx.Lui_ui.ui_scheduler ctx.ui_state_scope draft_slot initial in
  let busy = Signal.state_at ctx.Lui_ui.ui_scheduler ctx.ui_state_scope saving_slot None in
  let active = Signal.state_at ctx.Lui_ui.ui_scheduler ctx.ui_state_scope activation_slot "" in
  let session = Signal.state_at ctx.Lui_ui.ui_scheduler ctx.ui_state_scope session_slot None in
  if Runtime.signal_get active <> activation then begin
    Runtime.signal_set active activation;
    Runtime.signal_set draft initial;
    Runtime.signal_set busy None;
    Runtime.signal_set session None
  end;
  let context = Runtime.repo (), Runtime.route () in
  let alive () = not (Signal.scope_is_disposed ctx.ui_state_scope)
    && context = (Runtime.repo (), Runtime.route ())
    && Runtime.signal_get active = activation && current_activation () in
  let create_session () =
  let mount_token = Ui_services.env_random_uuid () in
  let uuid = Option.value comment_uuid ~default:(Ui_services.env_random_uuid ()) in
  let owner : Editor_state.draft_owner = object (self)
    method current = alive ()
    method asset_target = asset_target
    method changed value =
      if alive () then begin
        Runtime.signal_set draft value;
        Option.iter (fun area -> save_draft area value) area_uuid
      end
    method dismiss = if alive () then Option.iter (fun cancel -> cancel ()) on_cancel
    method submit original =
      match Editor_state.editing () with
      | Some editing when alive () && editing.Editor_state.uuid = uuid
          && editing.owner = Editor_state.Explicit_draft (self :> Editor_state.draft_owner)
          && Runtime.signal_get busy = None ->
          let current () = alive () && match Editor_state.editing () with
            | Some live -> live.Editor_state.epoch == editing.epoch
            | None -> false in
          let content = String.trim original in
          if content <> "" then begin
            Runtime.signal_set busy (Some mount_token);
            (let* op = prepare content in
             if not (current ()) then Js.Promise.resolve () else
             let* () = Ops.apply_and_refresh [op] in
             if current () then begin
               if Runtime.signal_get busy = Some mount_token then Runtime.signal_set busy None;
               if Runtime.signal_get draft = original then begin
                 Option.iter (fun area ->
                   if load_draft area = original then save_draft area "") area_uuid;
                 Editor_actions.update_model uuid (fun m -> Edit_model.set_source m "");
                 if area_uuid <> None then Editor_actions.request_focus uuid 0
                 else Editor_actions.dismiss_draft ~notify:false editing;
                 on_saved ()
               end
             end;
             Js.Promise.resolve ())
            |> Js.Promise.catch (fun error ->
                 Ui_services.log_error ("Comment save failed", error);
                 if current () then begin
                   if Runtime.signal_get busy = Some mount_token then Runtime.signal_set busy None;
                   Toast.error (I.t "block.comments/save-error")
                 end;
                 Js.Promise.resolve ()) |> ignore
          end else Option.iter (fun area ->
            Runtime.signal_set busy (Some mount_token);
            let next = Ui_services.env_random_uuid () in
            (let* () = Ops.apply_and_refresh [Ops.insert_blocks
                 [Wire.Map [Wire.String "block/uuid", Wire.Uuid next;
                    Wire.String "block/title", Wire.String ""]] area ~sibling:true] in
             if current () then begin
               Runtime.signal_set busy None;
               Editor_actions.dismiss_draft editing;
               Editor_actions.enter_edit ~scope next 0
             end;
             Js.Promise.resolve ())
            |> Js.Promise.catch (fun error ->
              Ui_services.log_error ("Empty comment exit failed", error);
              if current () then begin
                Runtime.signal_set busy None;
                Toast.error (I.t "block.comments/save-error")
              end;
              Js.Promise.resolve ()) |> ignore) area_uuid
      | _ -> ()
  end in
  Signal.on_dispose ctx.ui_state_scope (fun () ->
    (match Editor_state.editing () with
     | Some e when e.Editor_state.owner = Editor_state.Explicit_draft owner ->
         Editor_actions.dismiss_draft ~notify:false e
     | _ -> ());
    if not (Signal.scope_is_disposed ctx.ui_state_scope)
       && Runtime.signal_get busy = Some mount_token then Runtime.signal_set busy None);
  uuid, owner, ref false in
  let uuid, owner, started = match Runtime.signal_get session with
    | Some current -> current
    | None ->
        let current = create_session () in
        Runtime.signal_set session (Some current);
        current in
  let owns () = alive () && match Editor_state.editing () with
    | Some e -> e.Editor_state.owner = Editor_state.Explicit_draft owner
    | None -> false in
  let cancel () = if owns () then Option.iter (fun e -> Editor_actions.dismiss_draft e)
      (Editor_state.editing ()) in
  let activate _ =
    if owns () then Editor_actions.request_focus uuid (Editor_actions.caret_of uuid)
    else if not !started then begin
      started := true;
      Editor_actions.enter_draft ~uuid ~scope ~buffer:(Runtime.signal_get draft) ~owner
    end
  in
  let disabled content saving = String.trim content = "" || saving <> None in
  (row ~style_class:"ls-comment-box" ~gap:8 ~cross:`end_ ~min_width:0
    [ column ~grow:1. ~min_width:0 ~min_height:34
        ~on_appear:activate ~padding_horizontal:7 ~padding_vertical:5
        [ overlay
            ([Editor_surface.mount ~owner uuid scope]
             @ match placeholder with
               | None -> []
               | Some placeholder ->
                   [ if_ ~test:(reactive (fun content editing ->
                         content = ""
                         && (match editing with
                             | Some (e : Editor_state.editing)
                               when e.Editor_state.uuid = uuid && e.scope = scope
                                    && e.owner = Editor_state.Explicit_draft owner ->
                                 (e.Editor_state.model).Edit_model.source = "" && not (Edit_model.composing e.Editor_state.model)
                             | _ -> true))
                         (Signal.value draft) (Editor_state.editing_sig ()))
                       (align `top_leading
                          (box ~inert:true
                             [ Ui_components.with_props [P.opacity 0.72]
                                 (text ~font_size:"1rem" ~line_height:"24px" ~font_weight:400
                                    ~foreground:secondary ~value:placeholder []) ])) ]) ]
    ; row ~style_class:"ls-comment-box-actions" ~gap:6 ~cross:`center ~margin_bottom:6
        ((match on_cancel, show_cancel with
          | Some _, true ->
              [ Ui_components.button ~variant:`ghost ~size:`sm ~text:(I.t "ui/cancel")
                  ~on_press:(fun _ -> cancel ()) [] ]
          | _ -> [])
         @ [ reactive ~equal:Bool.equal (fun inactive ->
             Ui_components.icon_button ~variant:`ghost ~size:`sm
               ~style_class:"ls-comment-submit" ~icon:(`app "send") ~label:(I.t "ui/submit")
               ~width:24 ~height:24 ~padding:0 ~corner_radius:5
               ~style:(Slot_style.make ~disabled_opacity:0.45
                 ~hover_foreground:(if inactive then secondary else surface)
                 ~hover_background:(if inactive then "transparent" else
                   "var(--ls-link-text-hover-color, var(--ls-link-text-color))") ())
               ~disabled:inactive ~background:(if inactive then "transparent" else accent)
               ~foreground:(if inactive then secondary else surface)
               ~on_press:(fun _ -> if owns () then Editor_actions.submit_draft uuid) [])
             (Logseq_el.own ctx (Signal.map2 disabled (Signal.value draft) (Signal.value busy))) ]) ]))

let comment_body ~scope ~area_uuid st (comment : Model.block Signal.signal) =
  let uuid = Option.value (Signal.get comment).block_uuid ~default:"" in
  reactive ~equal:(fun a b -> a.editing = b.editing)
    (fun state ->
      if Option.map fst state.editing = Some uuid then
        let activation = snd (Option.get state.editing) in
        let current_activation () = (Runtime.signal_get st).editing = Some (uuid, activation) in
        let finish () = update st (fun s ->
          if s.editing = Some (uuid, activation) then {s with editing = None} else s) in
        editor_box ~comment_uuid:uuid ~scope ~asset_target:area_uuid
          ~activation ~current_activation ~initial:(Signal.get comment).block_title
          ~on_cancel:finish ~on_saved:finish
          (Ops.save_block_parsed uuid)
      else
        reactive (fun (comment : Model.block) ->
          let content = Render.title_block ~self:uuid ~annot:true comment in
          let content = match comment.block_asset_type with
            | Some _ -> Asset_dom.content_view uuid comment :: content
            | None -> content in
          column ~style_class:"ls-comment-body" ~min_width:0
            (content
             @ [reactions_el ~initial_reactions:(reaction_summary_of_block comment)
                  ~load_initially:(not comment.block_reactions_loaded) uuid])) comment)
    (Signal.value st)

let comment_actions ~(hover : bool Signal.state) ~(focus_within : bool Signal.state) st (comment : Model.block) =
  let uuid = Option.value comment.block_uuid ~default:"" in
  let action ?(hover_ink = primary) id icon label callback =
    Ui_components.icon_button ~key:id ~accessibility_identifier:id ~variant:`ghost
      ~foreground:secondary ~style:(Slot_style.make ~hover_foreground:hover_ink
        ~hover_background:divider ())
      ~width:26 ~height:26 ~min_width:26 ~padding:0 ~corner_radius:9
      ~label ~tooltip:label ~icon ~on_press:(fun _ -> callback ()) [] in
  if Ui_services.env_publishing () then Logseq_el.nothing else
  Ui_components.with_props [P.shadow "0 2px 8px rgb(0 0 0 / 12%)"]
  (row ~style_class:"ls-comment-actions" ~gap:1 ~cross:`center ~transition:"opacity 120ms ease"
    ~on_focus_within:(Runtime.signal_set focus_within)
    ~opacity:(reactive (fun h f -> if h || f then 1. else 0.)
      (Signal.value hover) (Signal.value focus_within))
    ~padding:3 ~margin_right:8 ~corner_radius:14 ~border_width:1
    ~border_color:divider ~background:surface
    [ action ("cr-" ^ uuid) (`app "mood-smile") (I.t "command.editor/add-reaction")
        (fun () -> open_reaction_picker uuid ("cr-" ^ uuid))
    ; if Comments_ops.comment_owned_by ~current_user:(Rtc_flows.user_uuid ()) comment then
        row ~gap:1
          [ action ("ce-" ^ uuid) (`app "edit") (I.t "editor/click-to-edit")
              (fun () -> update st (fun s -> {s with editing = Some (uuid, Ui_services.env_random_uuid ())}))
          ; action ~hover_ink:"var(--lx-red-11, var(--rx-red-11))"
              ("cd-" ^ uuid) (`app "trash") (I.t "ui/delete")
              (fun () -> Comments_ops.delete uuid) ]
      else Logseq_el.nothing ])

let comment_avatar (comment : Model.block) =
  let author = comment.block_created_by in
  let name = Option.value (Option.bind author (fun a -> a.Model.author_name)) ~default:"" in
  match Option.bind author (fun a -> a.Model.author_avatar) with
  | Some url when String.trim url <> "" ->
      image ~style_class:"ls-comment-avatar" ~width:22 ~height:22
        ~corner_radius:11 ~url ~alt:name []
  | _ ->
      Collaborators.user_avatar ~size:22
        ?uuid:(Option.bind author (fun a -> a.Model.author_uuid)) name

(* cljs comments-model/comment-time-label: same-day comments show the
   bare wall-clock time ("1:45 AM"), yesterday prefixes the translated
   "Yesterday at", older comments use the locale short date + time.
   comment-time-title is the "yyyy-MM-dd HH:mm" tooltip. *)
let comment_time_parts created_at =
  let open Dates in
  let f = fields created_at in
  let h12 = match f.hours mod 12 with 0 -> 12 | h -> h in
  let ampm = if f.hours < 12 then "AM" else "PM" in
  let time = Printf.sprintf "%d:%02d %s" h12 f.minutes ampm in
  let same_day a b = a.year = b.year && a.month = b.month && a.day = b.day in
  let now = date_now () in
  let label =
    if same_day f (fields now) then time
    else if same_day f (fields (shift_day now (-1))) then
      I.tf "block.comments/yesterday-at" [time]
    else I.tf "block.comments/date-at-time" [short_date_of_ts created_at; time]
  in
  let title =
    Printf.sprintf "%04d-%02d-%02d %02d:%02d" f.year f.month f.day f.hours f.minutes
  in
  (label, title)

let comment_row ~scope ~area_uuid st (comment : Model.block Signal.signal) =
 Lui_elements.scoped (fun ctx ->
  let uuid = Option.value (Signal.get comment).block_uuid ~default:"" in
  let hover = Signal.state ctx.Lui_ui.ui_scheduler false in
  let focus_within = Signal.state ctx.Lui_ui.ui_scheduler false in
  row ~key:("comment-" ^ uuid) ~min_width:0 ~cross:`start
    ~accessibility_identifier:("comment-" ^ uuid)
    ~on_pointer_enter:(fun _ ->
      Signal.set hover true;
      Runtime.flush ())
    ~on_pointer_leave:(fun _ ->
      if Runtime.signal_get hover then (
        Signal.set hover false;
        Runtime.flush ()))
    [ row ~style_class:"ls-comment-row" ~gap:8 ~cross:`start ~grow:1.
        ~padding_horizontal:2 ~padding_vertical:6 ~min_width:0
        ((if Rtc_flows.user_uuid () = None then [] else
            [box ~margin_top:4 [reactive comment_avatar comment]])
        @ [column ~style_class:"ls-comment-main" ~grow:1. ~min_width:0
        [ reactive (fun (comment : Model.block) ->
            let author = Option.bind comment.block_created_by (fun a -> a.Model.author_name) in
            let time_children =
              match comment.block_created_at with
              | Some created_at when created_at > 0. ->
                  let label, title = comment_time_parts created_at in
                  [ Ui_components.with_props [P.opacity 0.72]
                      (text ~style_class:"ls-comment-time" ~value:label ~foreground:secondary
                         ~font_size:"0.75rem" ~font_weight:400
                         ~data_attrs:["data-tooltip", title] []) ]
              | _ -> []
            in
            row ~style_class:"ls-comment-meta" ~gap:6 ~cross:`center ~flex_wrap:`wrap
              ((if Rtc_flows.user_uuid () = None then [] else
                Option.to_list (Option.map (fun name ->
                  typography "0.75rem" 600 (text ~value:name [])) author))
               @ time_children)) comment
        ; comment_body ~scope ~area_uuid st comment ]])
    ; reactive (comment_actions ~hover ~focus_within st) comment ])

let add_box ~scope area_uuid : t =
 Lui_elements.scoped (fun ctx ->
  let opened = Signal.state_at ctx.Lui_ui.ui_scheduler ctx.ui_state_scope reply_open_slot None in
  let open_reply () = if Runtime.signal_get opened = None then
    Runtime.signal_set opened (Some (Ui_services.env_random_uuid ())) in
  (column ~style_class:"ls-comment-add" ~padding:8 ~min_width:0 ~background:surface
    [ reactive (function
        | Some activation ->
          editor_box ~area_uuid ~scope ~asset_target:area_uuid
            ~activation ~current_activation:(fun () -> Runtime.signal_get opened = Some activation)
            ~initial:(load_draft area_uuid) ~show_cancel:false
            ~placeholder:(I.t "block.comments/placeholder")
            ~on_cancel:(fun () ->
              if Runtime.signal_get opened = Some activation then Runtime.signal_set opened None)
            ~on_saved:(fun () -> ())
            (fun content ->
              let* block = Ops.block_map_parsed (Ui_services.env_random_uuid ()) content in
              let block = match block with
                | Wire.Map fields -> Wire.Map ((Wire.Keyword "block/tags",
                    Wire.Set [Wire.Keyword Comments_ops.comment_ident]) :: fields)
                | _ -> invalid_arg "Parsed comment must be a block map" in
              Js.Promise.resolve (Ops.insert_blocks ~bottom:true [block] area_uuid ~sibling:false))
        | None ->
          Ui_components.with_props [P.opacity 0.72; P.cursor `text; P.font_size "1rem";
            P.line_height "1.5"; P.font_weight 400; P.hover_foreground secondary;
            P.hover_background "transparent"]
          (Ui_components.button ~variant:`ghost ~style_class:"ls-comment-reply-placeholder"
            ~height:34 ~foreground:secondary ~padding_horizontal:7 ~padding_vertical:5 ~main:`start
            ~text_alignment:`start
            ~on_appear:(fun _ ->
              if Comments_ops.take_reply_focus_request area_uuid then
                open_reply ())
            ~label:(I.t "block.comments/placeholder")
            ~text:(let draft = load_draft area_uuid in
              if draft = "" then I.t "block.comments/placeholder" else draft)
            ~on_press:(fun _ ->
              ignore (Comments_ops.take_reply_focus_request area_uuid);
              open_reply ()) []))
        (Signal.value opened) ]))

let header ~scope st (block : Model.block) count : t =
 Lui_elements.scoped (fun _ ->
  let uuid = Option.value block.block_uuid ~default:"" in
  (row ~style_class:"ls-comments-header" ~gap:8 ~cross:`center ~min_height:30
    ~padding_horizontal:10 ~padding_vertical:5
    [ reactive (fun editing ->
        if Option.fold ~none:false
            ~some:(fun e -> e.Editor_state.uuid = uuid && e.scope = scope) editing then
          column ~style_class:"ls-comments-title-editor" ~grow:1. ~min_width:0
            [Editor_surface.mount uuid scope]
        else
          typography "0.75rem" 600
            (Ui_components.button ~variant:`ghost ~style_class:"ls-comments-label"
              ~height:20 ~min_width:0 ~padding:0 ~label:(I.t "editor/click-to-edit")
              ~disabled:(Ui_services.env_publishing ())
              ~data_attrs:[ ("data-area-uuid", uuid) ]
              ~text:(let title = String.trim block.block_title in
                if title = "" then I.t "block.comments/label" else title)
              ~on_press:(fun _ -> Editor_actions.enter_edit ~scope uuid (-1)) []))
        (Editor_state.editing_sig ())
    ; typography "0.75rem" 400
        (text ~style_class:"ls-comments-count" ~foreground:secondary ~value:(string_of_int count) [])
    ; spacer ~grow:1. []
    ; reactive (fun state ->
      if Option.fold ~none:false ~some:(fun targets -> List.length targets > 1) state.target_titles then
        Ui_components.with_props [P.font_size "0.75rem"; P.font_weight 400;
          P.opacity 0.72; P.hover_opacity 1.; P.hover_foreground primary]
        (Ui_components.button ~variant:`ghost ~height:20 ~padding:0 ~foreground:secondary
          ~style_class:"ls-comments-targets-toggle" ~text:(I.t "block.comments/on-those-blocks")
          ~on_press:(fun _ -> update st (fun s -> {s with targets_open = not s.targets_open})) [])
      else Logseq_el.nothing) (Signal.value st) ]))

let load_targets st ids : t =
 Lui_elements.scoped (fun ctx ->
  let repo = Runtime.repo () in
  let alive () = not (Signal.scope_is_disposed ctx.Lui_ui.ui_scope) && Runtime.repo () = repo in
  (let* targets = if ids = [] then Js.Promise.resolve [] else fetch_target_titles ids in
   if alive () then update st (fun s -> {s with target_titles = Some targets});
   Js.Promise.resolve ())
  |> Js.Promise.catch (fun error ->
    if alive () then begin
      update st (fun s -> {s with target_titles = None});
      Ui_services.log_error ("Comment targets failed", error);
      Toast.error (I.t "block.comments/load-targets-error")
    end;
    Js.Promise.resolve ()) |> ignore;
  Logseq_el.nothing)

let area_el ?(scope = "main") (blocks : Model.block Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  let st = Signal.state_at ctx.Lui_ui.ui_scheduler ctx.ui_state_scope area_slot
      { targets_open = false; editing = None; target_titles = None } in
  (reactive ~equal:(fun (a : Model.block) b -> a.block_uuid = b.block_uuid)
    (fun block ->
    let uuid = Option.value block.block_uuid ~default:"" in
    let list_id = "comments-list-" ^ scope ^ "-" ^ uuid in
    column ~style_class:"ls-comments-area"
      ~accessibility_identifier:("area-" ^ uuid)
      ~on_appear:(fun _ -> Comments_ops.reveal_if_requested uuid)
      ~min_width:0 ~grow:1.
      ~border_width:1 ~border_color:divider
      ~corner_radius:8 ~background:"var(--lx-gray-02, var(--ls-secondary-background-color))"
      [ reactive (fun (block : Model.block) -> load_targets st block.block_comment_target_ids) blocks
      ; reactive (fun (block : Model.block) (collapse : Editor_state.collapse_view) ->
          if Editor_state.effective_collapsed_in_view ~scope uuid block.block_default_collapsed collapse then
            typography "0.75rem" 400
              (Ui_components.button ~variant:`ghost ~style_class:"ls-comments-summary"
                ~height:30 ~foreground:secondary ~padding_horizontal:10 ~padding_vertical:5 ~main:`start
                ~text_alignment:`start
                ~text:(collapsed_label block)
                ~on_press:(fun _ -> Editor_state.set_collapsed ~scope uuid false) [])
          else header ~scope st block (List.length (comments_of block))) blocks (Editor_state.collapse_sig ())
      ; if_ ~test:(reactive (fun (block : Model.block) (collapse : Editor_state.collapse_view) ->
            not (Editor_state.effective_collapsed_in_view ~scope uuid block.block_default_collapsed collapse))
            blocks (Editor_state.collapse_sig ()))
        (column ~min_width:0 [
        reactive ~equal:(fun a b -> a.targets_open = b.targets_open && a.target_titles = b.target_titles)
          (fun state -> if not state.targets_open ||
              Option.fold ~none:true ~some:(fun targets -> List.length targets <= 1) state.target_titles
            then Logseq_el.nothing else
            column ~style_class:"ls-comments-targets" ~gap:4 ~padding_horizontal:10
              ~margin_bottom:8
              (List.map (fun (target, title) ->
                Ui_components.button ~key:target ~variant:`ghost ~main:`start
                  ~style_class:"ls-comments-target" ~text:"" ~label:title
                  ~height:24 ~padding:0 ~gap:7 ~min_width:0 ~corner_radius:0 ~background:surface
                  ~on_press:(fun _ -> Ui_services.nav_set_hash
                    (Runtime.nav_hash ("#/page/" ^ target)))
                  [ box ~width:2 ~height:24 ~background:accent []
                  ; text ~value:title ~min_width:0 ~grow:1. ~margin_right:7
                      ~font_size:"0.75rem" ~foreground:secondary ~white_space:`nowrap
                      ~overflow:`hidden ~text_overflow:`ellipsis [] ])
                (Option.value state.target_titles ~default:[])))
          (Signal.value st)
      ; if_ ~test:(reactive (fun (block : Model.block) -> block.block_children <> []) blocks)
          (scroll ~orientation:`vertical ~max_height:320
          ~accessibility_identifier:list_id
          [ column ~style_class:"ls-comments-list" ~padding_horizontal:8 ~padding_vertical:4
              ~min_width:0
              [ keyed ~source:(reactive (fun (block : Model.block) ->
                    comments_of block) blocks)
                  ~key:(fun (comment : Model.block) -> comment.block_uuid)
                  ~cmp:compare ~mount:(comment_row ~scope ~area_uuid:uuid st)
              ; reactive ~equal:(fun (a : Model.block) b ->
                    List.map (fun c -> c.Model.block_uuid) (comments_of a)
                    = List.map (fun c -> c.Model.block_uuid) (comments_of b))
                  (fun (block : Model.block) ->
                    let ids =
                      List.map
                        (fun (comment : Model.block) ->
                          Option.value comment.block_uuid ~default:"")
                        (comments_of block)
                    in
                    (* A changing key remounts the sentinel; [on_appear]
                       does not fire again when [reactive] retains an
                       otherwise identical box. *)
                    let bottom_key =
                      "comments-bottom-" ^ uuid ^ "-" ^ String.concat "|" ids
                    in
                    box ~key:bottom_key ~height:0 ~on_appear:(fun _ ->
                      Option.iter (fun list ->
                        list.Ui_services.set_scroll_top 1e9)
                        (Ui_services.dom_by_id list_id)) []) blocks ] ])
      ; if Ui_services.env_publishing () then Logseq_el.nothing else
          box ~height:1 ~background:divider []
      ; if Ui_services.env_publishing () then Logseq_el.nothing else
          reactive ~equal:(fun (a : Model.block) b -> a.block_uuid = b.block_uuid)
            (fun block -> add_box ~scope (Option.value block.block_uuid ~default:"")) blocks ]) ]) blocks))
