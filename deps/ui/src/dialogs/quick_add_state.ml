(* Quick-add dialog state: the built-in "Quick add" page's block tree plus
   its page uuid, rendered editable inside the dialog (editing container
   "quick-add"). [latest] mirrors the signal so writes made before the
   dialog mounts (open flow fetches blocks first) still apply. *)

open Promise_ext
type t =
  { page_uuid : string option
  ; blocks : Model.block list
  }

let empty = { page_uuid = None; blocks = [] }
let latest = ref empty
include State_cell.Make (struct
  type nonrec t = t
  let name = "quick-add"
end)

let standalone = ref false
let try_lock_editor : (unit -> (unit -> unit) option) option ref = ref None
let on_close : (unit -> unit) option ref = ref None
let ensure ctx = mount ctx !latest

let value () = !latest

let publish state =
  latest := state;
  match !st with
  | Some s ->
      Signal.update s (fun _ -> !latest);
      Runtime.flush ()
  | None -> ()

(* A text save queued before a local move must not fetch the old hierarchy
   while that move is waiting for the save. Worker reads never supersede
   other queued saves, only local changes to the draft do. *)
let local_revision = ref 0
let revision () = !local_revision

let set f =
  let state = f !latest in
  incr local_revision;
  publish state

let reset () = set (fun _ -> empty)

let drafts blocks =
  match Option.bind (Ui_services.storage_get "id-token") (fun token ->
    Auth_token.claim token "sub") with
  | None -> blocks
  | Some user ->
      List.filter (fun (block : Model.block) ->
        match block.block_created_by with
        | None -> true
        | Some author -> author.Model.author_uuid = Some user) blocks

(* A later transaction can finish fetching before an earlier one. Only the
   newest request for the still-mounted draft may publish its snapshot. *)
let latest_request = ref 0
let refresh ?(current = fun () -> true) () =
  match (Runtime.model ()).Model.repo, !latest.page_uuid with
  | Some repo, Some puuid when current () ->
      incr latest_request;
      let request = !latest_request and before = !latest in
      let* w =
        Runtime.invoke3 "thread-api/get-page-blocks-tree"
          (Wire.String repo) (Wire.Uuid puuid) Wire.Nil
      in
      if request = !latest_request && current () && Runtime.repo () = repo && !latest == before then begin
        let blocks = Model.merge_blocks before.blocks (drafts (Decode.blocks_of_wire w)) in
        if not (List.equal ( == ) before.blocks blocks) then publish { before with blocks }
      end;
      Js.Promise.resolve ()
  | _ -> Js.Promise.resolve ()
