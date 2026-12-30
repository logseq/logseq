open Plugin_api
(* A submission owns its attachments. The editor is immediately available for
   another draft, including while the previous answer is being committed. *)
module C = Chats_client
module G = Chats_graph

type citation = { uuid : string option; label : string; content : Moji.t }
type t = { text : string; files : C.file list; notes : citation list }

let same_citation a b =
  a.uuid = b.uuid && a.label = b.label && Moji.equal a.content b.content

let has_citation note notes = List.exists (same_citation note) notes

let empty = { text = ""; files = []; notes = [] }
let steer original update =
  { text = Ui_unicode.trim_js_whitespace original.text ^ "\n\n" ^ Ui_unicode.trim_js_whitespace update.text;
    files = original.files @ update.files;
    notes = original.notes @ List.filter (fun note -> not (has_citation note original.notes)) update.notes }

let files_fit count size = count <= 8 && size <= 10485760.
let ready d = Ui_unicode.trim_js_whitespace d.text <> ""
let supports (m:C.model) (file:C.file) = match file.mime with
  | "text/plain" -> true
  | "application/pdf" -> m.pdf
  | _ -> m.vision

let input d =
  let text = Ui_unicode.trim_js_whitespace d.text in
  let text = match d.notes with
    | [] -> text
    | notes -> text ^ "\n\n" ^ G.quote_untrusted_notes
        (String.concat "\n\n" (List.map (fun note -> Ui_text.to_string note.content) notes)) in
  [{ G.role = User; text }]

let validate model d =
  let size = List.fold_left (fun total (f:C.file) -> total + f.size) 0 d.files in
  if not (files_fit (List.length d.files) (float size)) then Error "chats/file-large"
  else if not (List.for_all (supports model) d.files) then Error "chats/unsupported"
  else
    let items = input d in
    if C.text_fits items d.files then Ok items else Error "chats/text-large"

let recall messages index =
  List.rev messages |> List.filter_map (fun (m:G.message) ->
    match m.role with User -> Some m.text | Assistant -> None)
  |> fun prompts -> List.nth_opt prompts index

let short n s =
  Ui_unicode.truncate_utf16 ~preserve_graphemes:true s (Ui_unicode.utf16_budget n)

let citation uuid label content =
  let content = Ui_text.of_string_lossy content
    |> Moji.truncate ~preserve_graphemes:true ~max_units:(Ui_unicode.utf16_budget 12000) in
  {uuid; label; content}

let page uuid title blocks =
  let rec collect acc (b:Model.block) =
    List.fold_left collect (b.block_title :: acc) b.block_children in
  let lines = List.fold_left collect [title] blocks in
  citation uuid title (String.concat "\n" (List.rev lines))

let selected () =
  let selected_text () =
    match Editor_state.editing () with
    | Some e when Edit_model.has_selection e.model ->
        let lo, hi = Option.get (Edit_model.selection_range e.model) in
        (* Edit_model offsets and source both use the current host's units. *)
        Some (Some e.uuid, String.sub e.model.source lo (hi - lo))
    | _ -> Option.map (fun text -> None, text)
        (Ui_services.dom_text_selection ()) in
  match selected_text () with
  | Some (uuid, text) when Ui_unicode.trim_js_whitespace text <> "" ->
      Some (citation uuid (I18n.t "chats/selection") text)
  | _ ->
      match Editor_actions.selected_uuids () |> List.filter_map Editor_state.find with
      | [] -> None
      | (block:Model.block) :: _ as blocks ->
          let label = I18n.t1 "chats/blocks" (string_of_int (List.length blocks)) in
          Some (citation block.block_uuid label
            (String.concat "\n" (List.map (fun (b:Model.block) -> b.block_title) blocks)))

let load repo (title, (target:Layout_model.payload)) =
  let open Promise_ext in
  match target with
  | Page uuid ->
      let* rows = Runtime.invoke3 "thread-api/get-page-blocks-tree"
        (Wire.String repo) (Wire.Uuid uuid) Wire.Nil in
      (match rows with
       | Wire.Array _ | Wire.List _ -> Js.Promise.resolve (page (Some uuid) title (Decode.blocks_of_wire rows))
       | _ -> Js.Promise.reject (Failure "Missing chat page"))
  | Block uuid ->
      let* row = Runtime.invoke3 "thread-api/pull" (Wire.String repo)
        (Wire.String "[:block/title]") (Wire.Array [Wire.kw "block/uuid"; Wire.Uuid uuid]) in
      (match Wire.map_get_string row "block/title" with
       | Some value -> Js.Promise.resolve (citation (Some uuid) value value)
       | _ -> Js.Promise.reject (Failure "Missing chat reference"))
  | _ -> invalid_arg "Expected a page or block"

let pasted text =
  let payload = Platform.encode_utf8_bytes text in
  let size = String.length payload in
  if size < 32 * 1024 then None else
    let read () = Ui_task.resolve payload in
    Some {Ui_services.file_name="paste.txt"; file_parent_name=None;
      file_size=float size; file_relative_path=None; file_last_modified=None;
      file_fs_path=None; file_text=(fun () -> Ui_task.resolve text); file_binary=read}
