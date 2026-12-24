open Outline
module App = Lui_app

let create terminal page blocks =
  App.create (Lui_tui.backend terminal)
    (initial page blocks (Lui_tui.size terminal)) update View.view

let key ?submit ~save ~reload terminal app (key : Lui_tui.key) =
  let m = App.model app in
  let set next = ignore (App.send app (Replace next)); true in
  let browse = { m with mode = Browse; error = None } in
  let edit target text = set { browse with mode = Edit (target, text) } in
  let fail message = set { m with error = Some message } in
  let run label job =
    match submit with
    | None -> set (job ())
    | Some submit -> submit job; set { m with error = Some label }
  in
  let read focus = run "Refreshing..." (fun () ->
    match reload () with
    | Ok blocks -> refresh m blocks focus
    | Error message -> { browse with error = Some message })
  in
  let check_title id =
    Result.bind (reload ()) (fun blocks ->
      match selected m, Array.find_opt (fun b -> b.id = id) blocks with
      | Some original, Some current when original.title = current.title -> Ok ()
      | _ -> Error "Block changed. Copy draft, Ctrl-G then r to refresh")
  in
  let write target text more () =
    let check = match target with Update id -> check_title id | _ -> Ok () in
    match Result.bind check (fun () -> save target text) with
    | Error message -> { m with error = Some message }
    | Ok id ->
        let m = match target with
          | Child parent -> { m with folded = Ids.remove parent m.folded }
          | _ -> m in
        match reload () with
        | Error message -> { browse with error = Some ("Saved. " ^ message) }
        | Ok blocks ->
            let next = refresh m blocks (Some id) in
            if more then { next with mode = Edit (After id, "") }
            else next
  in
  let commit target text more =
    match target, selected m with
    | Update id, Some b when text = b.title ->
        if more then edit (After id) "" else set browse
    | _ when String.trim text = "" -> fail "Empty block. Ctrl-G cancels"
    | _ -> run "Saving..." (write target text more)
  in
  let open Lui_tui in
  match m.mode, key with
  | Edit _, Ctrl 'g' -> set browse
  | Edit ((Root | After _ | Child _), ""), Escape -> set browse
  | Edit (target, s), (Enter | Escape | Ctrl 's') -> commit target s (key = Enter)
  | Edit (After id, s), Tab ->
      (match selected m with
       | Some b when b.id = id && not b.linked -> edit (Child id) s
       | _ -> fail "Cannot add a child here")
  | Edit (Child id, s), Backtab -> edit (After id) s
  | Edit _, Ctrl 'c' -> fail "Ctrl-G discard, Esc save"
  | Find (_, origin), (Escape | Ctrl 'c') -> set (jump browse origin)
  | Find _, Enter -> if m.error = None then set browse else true
  | Find (s, origin), (Up | Ctrl 'p' | Down | Ctrl 'n') ->
      let delta = match key with Up | Ctrl 'p' -> -1 | _ -> 1 in
      set (find m s origin (m.cursor+delta) delta)
  | (Find _ | Edit _), (Up | Down | Page_up | Page_down | Tab | Backtab) -> true
  | (Find _ | Edit _), _ -> false
  | Help, _ -> set browse
  | Browse, (Text "q" | Ctrl 'c') -> stop terminal; true
  | Browse, Text "?" -> set { browse with mode = Help }
  | Browse, Text "/" -> set { browse with mode = Find ("", m.cursor) }
  | Browse, Text "r" -> read (Option.map (fun b -> b.id) (selected m))
  | Browse, (Home | End | Up | Down | Page_up | Page_down) ->
      let step = max 1 (m.rows-2) in
      let i = match key with
        | Home -> 0 | End -> Array.length m.visible
        | Up -> m.cursor-1 | Down -> m.cursor+1
        | Page_up -> m.cursor-step | _ -> m.cursor+step in
      set (jump browse i)
  | Browse, _ ->
      match key, selected m with
      | Left, Some b -> set (left browse b)
      | Right, Some b -> set (right browse b)
      | (Enter | Tab), Some { linked = true; _ } ->
          fail "Linked block. Open the source page to edit"
      | Enter, Some b -> edit (Update b.id) b.title
      | Text "o", Some b -> edit (After b.id) ""
      | Tab, Some b -> edit (Child b.id) ""
      | (Enter | Text "o"), None -> edit Root ""
      | _ -> true
