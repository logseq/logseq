open Promise_ext
module Ops = Outliner_ops

let link ~prettify title url =
  if String.trim url = "" then title
  else if prettify && Render_inline.is_video_url url then title ^ " {{video " ^ url ^ "}}"
  else if prettify && (String.starts_with ~prefix:"https://twitter.com/" url
                       || String.starts_with ~prefix:"https://x.com/" url)
          && Str_util.contains url "/status/" then "{{twitter " ^ url ^ "}}"
  else if title = "" || title = url then url
  else "[" ^ title ^ "](" ^ url ^ ")"

let format config ~now ~today ~text ~url =
  let template =
    Option.bind (Wire.get config "quick-capture-templates") (fun t -> Wire.map_get_string t "text")
    |> Option.value ~default:"**{time}** [[quick capture]]: {text} {url}" in
  let fields = Dates.fields now in
  let time = Printf.sprintf "%02d:%02d" fields.hours fields.minutes in
  let replace pat rep s = Str_util.replace_all s ~pat ~rep in
  template |> replace "{time}" time |> replace "{date}" today
           |> replace "{url}" url |> replace "{text}" (String.trim text)

let append_block repo target ~redirect text =
  let* page = Sdk_util.get_entity_for_repo repo target in
  let* page =
    if page <> Wire.Nil then Js.Promise.resolve page
    else
      let* _ = Sdk_util.apply_ops_for_repo ~origin:User_edit repo
          [Ops.create_page target] (Wire.Map []) in
      Sdk_util.get_entity_for_repo repo target
  in
  match Sdk_util.block_uuid_of page with
  | None -> Js.Promise.reject (Failure "Missing quick capture destination")
  | Some uuid ->
      let* last = Sdk_write.sibling_of repo uuid "last-child" in
      let target = Option.value ~default:uuid last and sibling = Option.is_some last in
      let* block = Ops.block_map_parsed_source ~origin_repo:repo ~source:false
          (Ui_services.env_random_uuid ()) text in
      if Runtime.repo () <> repo then Js.Promise.reject (Failure "Capture graph changed")
      else
        let* result = Ops.apply_and_refresh_result
            [Ops.insert_blocks ~replace_empty_target:sibling [block] target ~sibling] in
        let inserted = Ops.last_inserted_uuid result in
        if Runtime.repo () = repo then begin
          let current = Option.bind (Runtime.model ()).route_page (fun p -> p.page_uuid) in
          if redirect && current <> Some uuid then begin
            Option.iter Editor_actions.edit_after_navigation inserted;
            Runtime.mark_nav ();
            Ui_services.nav_set_hash (Runtime.nav_hash ("#/page/" ^ uuid))
          end else
            Option.iter (fun id ->
              if Option.is_some (Editor_state.find id) then Editor_actions.enter_edit id (-1)) inserted
        end;
        Js.Promise.resolve ()

let capture ~url ~title ~content ~page ~append =
  let model = Runtime.model () in
  let config = model.graph_config in
  let option name = Option.bind (Wire.get config "quick-capture-options") (fun opts -> Wire.get opts name) in
  let now = Dates.date_now () in
  let repo = Runtime.repo () in
  let* journal = Runtime.invoke2 "thread-api/get-journal-page-by-day" (Wire.String repo)
      (Wire.Int (Dates.journal_day_of now)) in
  if Runtime.repo () <> repo then Js.Promise.reject (Failure "Capture graph changed")
  else
  let today = match Wire.map_get_string journal "block/title" with
    | Some title -> title
    | None -> Dates.journal_title_of now in
  let value = Option.value ~default:"" in
  let url = link ~prettify:(option "prettify-url?" <> Some (Wire.Bool false)) (value title) (value url) in
  let text = format config ~now ~today ~text:(value content) ~url in
  let page = String.trim (value page) in
  match Editor_state.editing () with
  | Some edit when not append && not (Str_util.contains edit.buffer "[[quick capture]]") ->
      let insertion = if String.trim edit.buffer = "" then text else "\n" ^ text in
      let* _ = Sdk_ui.insert_at_editing_cursor (Js.Json.string insertion) Js.Json.null Js.Json.null Js.Json.null in
      Js.Promise.resolve ()
  | _ ->
      let target =
        if page = "TODAY" then today
        else if page <> "" then page
        else if option "insert-today?" = Some (Wire.Bool true) then today
        else match option "default-page" with
          | Some (Wire.String name) when name <> "" -> name
          | _ -> Option.value ~default:today (Option.bind model.route_page (fun p -> p.page_uuid))
      in
      let redirect = option "redirect-page?" = Some (Wire.Bool true) in
      Editor_actions.after_pending_input ~dismiss_drafts:false (fun () ->
        append_block repo target ~redirect text)
