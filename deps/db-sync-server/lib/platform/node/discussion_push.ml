open Datascript

external process_env : string Js.Dict.t = "env" [@@mel.module "process"]

let device_path = "/mobile/push-device"

let enabled () =
  match Js.Dict.get process_env "DISCUSSION_PUSH_ENABLED" with
  | Some "true" -> true
  | _ -> false

let uuid_string value =
  let hex char = (char >= '0' && char <= '9') || (char >= 'a' && char <= 'f') in
  String.length value = 36
  && List.for_all (fun index -> value.[index] = '-') [ 8; 13; 18; 23 ]
  && String.to_seq value
     |> Seq.mapi (fun index char -> index, char)
     |> Seq.for_all (fun (index, char) -> List.mem index [ 8; 13; 18; 23 ] || hex char)

let all_chars test value = String.for_all test value

let valid_token platform token =
  let length = String.length token in
  let lowercase_hex char = (char >= '0' && char <= '9') || (char >= 'a' && char <= 'f') in
  let fcm_char char =
    (char >= '0' && char <= '9') || (char >= 'a' && char <= 'z') || (char >= 'A' && char <= 'Z')
    || char = ':' || char = '_' || char = '-'
  in
  match platform with
  | "apns" | "apns-sandbox" -> length >= 32 && length <= 256 && all_chars lowercase_hex token
  | "fcm" -> length >= 20 && length <= 4096 && all_chars fcm_char token
  | _ -> false

let now_ms () = Js.Date.now ()

(* device registration, mirroring the worker handler: the PUT upserts one
   row per installation and steals a platform/token pair from any other
   installation; the DELETE removes exactly the caller's installation *)
let handle_register index_store claims request =
  let open Node_sqlite in
  let db = index_store.Index_store.db in
  let respond status body =
    Some { Node_http.status; response_body = Node_http.Text body; content_type = "application/json"; extra_headers = [] }
  in
  let error status message = respond status ("{\"error\":" ^ Js.Json.stringify (Js.Json.string message) ^ "}") in
  match claims.Auth.sub with
  | Some account when uuid_string account ->
    (match request.Node_http.http_method with
     | "PUT" | "DELETE" as method_ ->
       if method_ = "PUT" && not (enabled ()) then error 503 "Push notifications are unavailable"
       else
         let object_ =
           try Js.Json.decodeObject (Js.Json.parseExn (Node_buffer.to_utf8_string request.Node_http.body))
           with _ -> None
         in
         let field name = match object_ with Some object_ -> Js.Dict.get object_ name | None -> None in
         let string_field name = match field name with Some value -> Js.Json.decodeString value | None -> None in
         let installation = match string_field "installationId" with Some value -> value | None -> "" in
         if not (uuid_string installation) then error 400 "Invalid installation"
         else if method_ = "DELETE" then begin
           ignore (run2 (prepare db "DELETE FROM discussion_push_devices WHERE installation_id = ? AND user_id = ?") installation account);
           respond 204 ""
         end else begin
           let platform = match string_field "platform" with Some value -> value | None -> "" in
           let token = match string_field "token" with Some value -> value | None -> "" in
           let flag name =
             match field name with
             | Some value -> (match Js.Json.decodeBoolean value with Some flag -> Some (if flag then `Flag 1 else `Flag 0) | None -> Some `Invalid)
             | None -> None
           in
           if not (valid_token platform token) then error 400 "Invalid platform or token"
           else begin
             let comments = flag "comments" in
             let reactions = flag "reactions" in
             match comments, reactions with
             | Some `Invalid, _ | _, Some `Invalid -> error 400 "Invalid notification preferences"
             | _ ->
               (* `Invalid already returned above; only present-or-absent flags reach here *)
               let flag_json = function Some (`Flag value) -> Js.Json.number (float_of_int value) | _ -> Js.Json.null in
               ignore
                 (run3 (prepare db "DELETE FROM discussion_push_devices WHERE platform = ? AND token = ? AND installation_id <> ?")
                    platform token installation);
               ignore
                 (run_variadic (prepare db
                    "INSERT INTO discussion_push_devices (installation_id, user_id, platform, token, updated_at, comments, reactions) VALUES (?, ?, ?, ?, ?, COALESCE(?, 1), COALESCE(?, 1)) ON CONFLICT(installation_id) DO UPDATE SET user_id = excluded.user_id, platform = excluded.platform, token = excluded.token, updated_at = excluded.updated_at, comments = COALESCE(?, discussion_push_devices.comments), reactions = COALESCE(?, discussion_push_devices.reactions)")
                    [| Js.Json.string installation
                     ; Js.Json.string account
                     ; Js.Json.string platform
                     ; Js.Json.string token
                     ; Js.Json.number (now_ms ())
                     ; flag_json comments
                     ; flag_json reactions
                     ; flag_json comments
                     ; flag_json reactions
                     |]);
               respond 204 ""
           end
         end
     | _ -> None)
  | _ -> error 401 "unauthorized"

(* event extraction, mirroring the worker's event-routes *)

let datoms_of db index ?e ?a ?v () = Checksum.datoms db index ?e ?a ?v ()

let first_value db eid attr =
  match datoms_of db Eavt ~e:eid ~a:attr () with
  | datom :: _ -> Some datom.v
  | [] -> None

let value_string = function String value -> Some value | _ -> None
let value_ref = function Ref value -> Some value | _ -> None
let value_uuid = function Uuid value -> Some value | _ -> None

let ref_attr db eid attr =
  match first_value db eid attr with Some (Ref value) -> Some value | _ -> None

let truthy value = match value with Nil | Bool false -> false | _ -> true

let live db eid =
  (match first_value db eid "block/uuid" with Some _ -> true | None -> false)
  && (match first_value db eid "logseq.property/recycled?" with Some value -> not (truthy value) | None -> true)

let author db eid =
  match ref_attr db eid "logseq.property/created-by-ref" with
  | Some profile ->
    (match first_value db profile "block/uuid" with
     | Some (Uuid uuid) -> Some uuid
     | _ -> None)
  | None -> None

let class_members db eid =
  datoms_of db Eavt ~e:eid ~a:"block/tags" ()
  |> List.filter_map (fun datom -> value_ref datom.v)

let has_class db eid ident =
  match Datascript.entid db "db/ident" (Keyword ident) with
  | Some class_eid -> List.mem class_eid (class_members db eid)
  | None -> false

let position db eid =
  let order = match first_value db eid "block/order" with Some (String value) -> value | _ -> "" in
  let uuid = match first_value db eid "block/uuid" with Some (Uuid value) -> value | _ -> "" in
  (order, uuid)

let position_before (order_a, uuid_a) (order_b, uuid_b) =
  compare order_a order_b < 0 || (order_a = order_b && compare uuid_a uuid_b < 0)

let take count items =
  let rec loop remaining acc count =
    if count <= 0 then List.rev acc
    else match remaining with
      | [] -> List.rev acc
      | item :: rest -> loop rest (item :: acc) (count - 1)
  in
  loop items [] count

let distinct items =
  let rec loop remaining seen acc =
    match remaining with
    | [] -> List.rev acc
    | item :: rest ->
      if List.mem item seen then loop rest seen acc
      else loop rest (item :: seen) (item :: acc)
  in
  loop items [] []

(* control characters, bidi control and isolation characters collapse with
   whitespace into single spaces, matching the worker's two-step replace *)
let utf8_width byte =
  if byte < 0x80 then 1
  else if byte land 0xf0 = 0xf0 then 4
  else if byte land 0xe0 = 0xc0 then 2
  else 3

let decode_cp text index =
  let byte = Char.code text.[index] in
  let width = utf8_width byte in
  let width = min width (String.length text - index) in
  let code =
    if width = 1 then byte
    else if width = 2 then
      ((byte land 0x1f) lsl 6) lor (Char.code text.[index + 1] land 0x3f)
    else if width = 3 then
      ((byte land 0x0f) lsl 12) lor ((Char.code text.[index + 1] land 0x3f) lsl 6) lor (Char.code text.[index + 2] land 0x3f)
    else byte
  in
  (width, code)

let sanitize_text value =
  let buffer = Buffer.create (String.length value) in
  let length = String.length value in
  let rec loop index pending_space =
    if index < length then begin
      let width, code = decode_cp value index in
      let is_control =
        code <= 0x1f || code = 0x7f
        || (code >= 0x202a && code <= 0x202e) || (code >= 0x2066 && code <= 0x2069)
      in
      let is_space = code = 0x20 || code = 0x09 || code = 0x0a || code = 0x0d in
      if is_control || is_space then loop (index + width) true
      else begin
        if pending_space && Buffer.length buffer > 0 then Buffer.add_char buffer ' ';
        Buffer.add_substring buffer value index width;
        loop (index + width) false
      end
    end
  in
  loop 0 false;
  Buffer.contents buffer

let truncate_points text limit =
  let length = String.length text in
  let rec loop index count =
    if count = limit then (if index < length then Some index else None)
    else if index >= length then None
    else
      let width, _ = decode_cp text index in
      loop (index + width) (count + 1)
  in
  match loop 0 0 with
  | Some cut -> String.sub text 0 cut ^ "\xe2\x80\xa6"
  | None -> text

(* the worker truncates to `limit` code points so surrogate pairs survive *)
let short_text value limit =
  let text = String.trim (sanitize_text value) in
  if text = "" then None
  else Some (truncate_points text limit)

let display_name value =
  let contains_at = try ignore (String.index value '@'); true with Not_found -> false in
  if contains_at || uuid_string value then None
  else short_text value 64

let avatar_url_hosts =
  [ "logseq-user-public-metadata-bucket-prod.s3.amazonaws.com"
  ; "assets.logseq.com"
  ; "assets.logseq.io"
  ; "avatars.githubusercontent.com"
  ; "lh3.googleusercontent.com"
  ]

let avatar_url value =
  if String.length value > 512 || not (String.length value >= 8 && String.sub value 0 8 = "https://") then None
  else
    let rest = String.sub value 8 (String.length value - 8) in
    let host_end =
      match String.index_opt rest '/' with
      | Some slash -> slash
      | None -> String.length rest
    in
    let authority = String.sub rest 0 host_end in
    let valid_authority =
      List.exists (fun host -> authority = host) avatar_url_hosts
    in
    let remainder = String.sub rest host_end (String.length rest - host_end) in
    let clean_remainder =
      not (String.contains remainder '?') && not (String.contains remainder '#')
    in
    if valid_authority && clean_remainder then Some value else None

(* the emoji data table resolves shortcode ids to native glyphs; loaded
   lazily so the server still starts when the package is absent *)
type emoji_data

external require_emoji_data : string -> emoji_data = "require"
external emojis_table : emoji_data -> emoji_data = "emojis" [@@mel.get]
external emoji_at : emoji_data -> string -> emoji_data Js.undefined = "" [@@mel.get_index]
external skin_at : emoji_data -> int -> emoji_data Js.undefined = "" [@@mel.get_index]
external emoji_skins : emoji_data -> emoji_data = "skins" [@@mel.get]
external emoji_native : emoji_data -> string = "native" [@@mel.get]

let emoji_table = ref None

let valid_glyph_id value =
  let length = String.length value in
  let glyph_char char =
    (char >= '0' && char <= '9') || (char >= 'a' && char <= 'z') || (char >= 'A' && char <= 'Z')
    || char = '+' || char = '_' || char = '-'
  in
  length >= 1 && length <= 80 && all_chars glyph_char value

let reaction_glyph value =
  if not (valid_glyph_id value) then None
  else begin
    let table =
      match !emoji_table with
      | Some cached -> cached
      | None ->
        let loaded = try Some (require_emoji_data "@emoji-mart/data") with _ -> None in
        emoji_table := Some loaded;
        loaded
    in
    match table with
    | Some table ->
      (match Js.undefinedToOption (emoji_at (emojis_table table) value) with
       | Some entry ->
         (match Js.undefinedToOption (skin_at (emoji_skins entry) 0) with
          | Some skin -> (try Some (emoji_native skin) with _ -> None)
          | None -> None)
       | None -> None)
    | None -> None
  end

type event =
  { event_uuid : string
  ; kind : string
  ; recipients : string list
  ; sender_name : string option
  ; avatar : string option
  ; reaction : string option
  ; comment_preview : string option
  }

(* recipients of a comment event are the authors of the thread targets plus
   the authors of earlier comments in the thread; a reaction notifies only
   the target's author *)
let event_recipients db_before db_after event_eid =
  match ref_attr db_after event_eid "logseq.property.reaction/target" with
  | Some target when live db_after target ->
    (match author db_after target with Some value -> [ value ] | None -> [])
  | Some _ -> []
  | None ->
    (match ref_attr db_after event_eid "block/parent" with
     | Some thread when live db_after thread && has_class db_after thread "logseq.class/Comments" && not (has_class db_after event_eid "logseq.class/Comments") ->
       let target_blocks =
         datoms_of db_after Eavt ~e:thread ~a:"logseq.property.comments/blocks" ()
         |> List.filter_map (fun datom -> value_ref datom.v)
       in
       let targets =
         match target_blocks with
         | [] -> (match ref_attr db_after thread "block/parent" with Some parent -> [ parent ] | None -> [])
         | blocks -> blocks
       in
       let event_position = position db_after event_eid in
       let prior_comments =
         datoms_of db_before Eavt ~a:"block/parent" ~v:(Ref thread) ()
         |> List.map (fun datom -> datom.e)
         |> List.filter (fun earlier ->
           not (has_class db_before earlier "logseq.class/Comments")
           && position_before (position db_before earlier) event_position)
       in
       targets @ prior_comments
       |> List.filter (live db_after)
       |> List.filter_map (author db_after)
     | _ -> [])

let event_routes db_before db_after tx_data sender =
  if not (uuid_string sender) then []
  else begin
    let new_eids =
      tx_data
      |> List.filter_map (fun datom -> if datom.added && datom.a = "block/uuid" then Some datom.e else None)
      |> distinct
      |> take 32
    in
    new_eids
    |> List.filter_map (fun eid ->
      let fresh =
        match datoms_of db_before Eavt ~e:eid ~a:"block/uuid" () with
        | [] -> true
        | _ -> false
      in
      if fresh && live db_after eid && author db_after eid = Some sender then
        let recipients =
          event_recipients db_before db_after eid
          |> List.filter uuid_string
          |> List.filter (fun member -> member <> sender)
          |> distinct
          |> take 12
        in
        if recipients = [] then None
        else
          let reaction_target = ref_attr db_after eid "logseq.property.reaction/target" in
          let reaction = reaction_target <> None in
          let profile = ref_attr db_after eid "logseq.property/created-by-ref" in
          let profile_string attr =
            match profile with
            | Some profile_eid ->
              (match first_value db_after profile_eid attr with
               | Some (String value) -> Some value
               | _ -> None)
            | None -> None
          in
          let sender_name = match profile_string "logseq.property.user/name" with Some value -> display_name value | None -> None in
          let avatar = match profile_string "logseq.property.user/avatar" with Some value -> avatar_url value | None -> None in
          let glyph =
            if reaction then
              match first_value db_after eid "logseq.property.reaction/emoji-id" with
              | Some (String value) -> reaction_glyph value
              | _ -> None
            else None
          in
          let preview =
            if reaction then None
            else match first_value db_after eid "block/title" with
              | Some (String value) -> short_text value 140
              | _ -> None
          in
          let event_uuid =
            match first_value db_after eid "block/uuid" with
            | Some (Uuid value) -> value
            | _ -> ""
          in
          if event_uuid = "" then None
          else Some
            { event_uuid
            ; kind = (if reaction then "reaction" else "comment")
            ; recipients
            ; sender_name
            ; avatar
            ; reaction = glyph
            ; comment_preview = preview
            }
      else None)
  end

(* queueing mirrors the worker insert: both sender and recipient must still
   be members of the graph, the recipient must have a device accepting the
   event kind, and one sender may queue at most 60 events per minute *)
let insert_sql =
  "INSERT OR IGNORE INTO discussion_push_outbox (graph_id, event_id, recipient_id, sender_id, created_at, next_attempt_at, event_kind, sender_name, avatar_url, reaction_glyph, comment_preview) SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, CASE WHEN (SELECT graph_e2ee FROM graphs WHERE graph_id = ?) = 0 THEN ? END WHERE EXISTS (SELECT 1 FROM graphs WHERE graph_id = ? AND user_id = ? UNION SELECT 1 FROM graph_members WHERE graph_id = ? AND user_id = ?) AND EXISTS (SELECT 1 FROM graphs WHERE graph_id = ? AND user_id = ? UNION SELECT 1 FROM graph_members WHERE graph_id = ? AND user_id = ?) AND EXISTS (SELECT 1 FROM discussion_push_devices WHERE user_id = ? AND (CASE ? WHEN 'comment' THEN comments ELSE reactions END) = 1) AND (SELECT count(*) FROM discussion_push_outbox WHERE sender_id = ? AND created_at > ?) < 60"

let nullable_text = function
  | Some value -> Js.Nullable.return value
  | None -> Js.Nullable.null

let queue_events index_store graph_id sender events =
  if enabled () && uuid_string graph_id && events <> [] then begin
    let open Node_sqlite in
    let now = now_ms () in
    let text value = Js.Json.string value in
    let optional = function Some value -> Js.Json.string value | None -> Js.Json.null in
    let writes =
      events
      |> List.concat_map (fun event ->
        event.recipients
        |> List.map (fun recipient ->
          [| text graph_id
           ; text event.event_uuid
           ; text recipient
           ; text sender
           ; Js.Json.number now
           ; Js.Json.number now
           ; text event.kind
           ; optional event.sender_name
           ; optional event.avatar
           ; optional event.reaction
           ; text graph_id
           ; optional event.comment_preview
           ; text graph_id
           ; text sender
           ; text graph_id
           ; text sender
           ; text graph_id
           ; text recipient
           ; text graph_id
           ; text recipient
           ; text recipient
           ; text event.kind
           ; text sender
           ; Js.Json.number (now -. 60000.0)
           |]))
      |> take 60
    in
    match writes with
    | [] -> ()
    | _ ->
      let statement = prepare index_store.Index_store.db insert_sql in
      exec index_store.Index_store.db "begin";
      (try
         List.iter (fun params -> ignore (run_variadic statement params)) writes;
         exec index_store.Index_store.db "commit"
       with error ->
         (try exec index_store.Index_store.db "rollback" with _ -> ());
         raise error)
  end
