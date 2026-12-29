module Sqlite = Node_sqlite

type t = { db : Sqlite.database }
type crypto
external require_crypto : string -> crypto = "require"
external random_uuid_method : crypto -> string = "randomUUID" [@@mel.send]
let random_uuid () = random_uuid_method (require_crypto "crypto")

let nullable_string = function
  | Some value -> Js.Nullable.return value
  | None -> Js.Nullable.null

let nullable_int = function
  | Some value -> Js.Nullable.return value
  | None -> Js.Nullable.null

let open_index data_dir =
  Node_fs.mkdir_recursive (data_dir ^ "/index");
  let db = Sqlite.new_database (data_dir ^ "/index/index.sqlite") in
  List.iter (Sqlite.exec db)
    [ "create table if not exists graphs (graph_id TEXT primary key, graph_name TEXT, user_id TEXT, schema_version TEXT, graph_e2ee INTEGER DEFAULT 1, graph_ready_for_use INTEGER DEFAULT 1, created_at INTEGER, updated_at INTEGER)"
    ; "create table if not exists users (id TEXT primary key, email TEXT, email_verified INTEGER, username TEXT, created_at INTEGER)"
    ; "create table if not exists user_rsa_keys (user_id TEXT primary key, public_key TEXT, encrypted_private_key TEXT, created_at INTEGER, updated_at INTEGER)"
    ; "create table if not exists graph_members (user_id TEXT, graph_id TEXT, role TEXT, invited_by TEXT, created_at INTEGER, primary key (user_id, graph_id), check (role in ('manager', 'member')))"
    ; "create table if not exists graph_aes_keys (graph_id TEXT, user_id TEXT, encrypted_aes_key TEXT, created_at INTEGER, updated_at INTEGER, primary key (graph_id, user_id))"
    ; "create table if not exists personal_access_tokens (id TEXT primary key, user_id TEXT not null, graph_id TEXT not null, token_hash TEXT not null unique, token_prefix TEXT not null, permission TEXT not null, created_at INTEGER not null, expires_at INTEGER not null, check (permission in ('read', 'write', 'both')))"
    ; "create index if not exists idx_graph_members_graph_id_created_at on graph_members (graph_id, created_at)"
    ; "create index if not exists idx_graphs_user_id_updated_at on graphs (user_id, updated_at desc)"
    ; "create index if not exists idx_users_email on users (email)"
    ; "create index if not exists idx_personal_access_tokens_user_created_at on personal_access_tokens (user_id, created_at desc)"
    ; "create index if not exists idx_personal_access_tokens_graph_id on personal_access_tokens (graph_id)"
    ; "create table if not exists discussion_push_devices (installation_id TEXT primary key, user_id TEXT not null, platform TEXT not null check (platform in ('apns', 'apns-sandbox', 'fcm')), token TEXT not null, updated_at INTEGER not null, comments INTEGER not null default 1 check (comments in (0, 1)), reactions INTEGER not null default 1 check (reactions in (0, 1)), unique (platform, token))"
    ; "create index if not exists discussion_push_devices_by_user on discussion_push_devices (user_id, updated_at)"
    ; "create table if not exists discussion_push_outbox (graph_id TEXT not null, event_id TEXT not null, recipient_id TEXT not null, sender_id TEXT not null, created_at INTEGER not null, next_attempt_at INTEGER not null, attempts INTEGER not null default 0, event_kind TEXT check (event_kind in ('comment', 'reaction')), sender_name TEXT, avatar_url TEXT, reaction_glyph TEXT, comment_preview TEXT, primary key (graph_id, event_id, recipient_id))"
    ; "create index if not exists discussion_push_due on discussion_push_outbox (next_attempt_at)"
    ; "create index if not exists discussion_push_sender on discussion_push_outbox (sender_id, created_at)"
    ];
  { db }

let now_ms () = Js.Date.now ()

let upsert_user store (claims : Auth.claims) =
  match claims.sub with
  | None -> ()
  | Some user_id ->
    let statement =
      Sqlite.prepare store.db
        "insert into users (id, email, email_verified, username, created_at) values (?, ?, ?, ?, ?) on conflict(id) do update set email = excluded.email, email_verified = excluded.email_verified, username = excluded.username, created_at = coalesce(users.created_at, excluded.created_at)"
    in
    ignore
      (Sqlite.run5 statement user_id
         (nullable_string claims.email)
         (nullable_int (Some (if claims.email_verified then 1 else 0)))
         (nullable_string claims.username)
         (now_ms ()))

let user_id_by_email store email =
  let statement = Sqlite.prepare store.db "select id from users where email = ?" in
  match Js.undefinedToOption (Sqlite.get1 statement email) with
  | Some row -> Sqlite.string_option row "id"
  | None -> None

type graph =
  { graph_id : string
  ; graph_name : string option
  ; schema_version : string option
  ; graph_e2ee : bool
  ; graph_ready_for_use : bool
  ; created_at : float option
  ; updated_at : float option
  ; role : string option
  ; invited_by : string option
  }

let row_graph row =
  { graph_id = Sqlite.row_string row "graph_id"
  ; graph_name = Sqlite.string_option row "graph_name"
  ; schema_version = Sqlite.string_option row "schema_version"
  ; graph_e2ee = (try Sqlite.row_int row "graph_e2ee" <> 0 with _ -> true)
  ; graph_ready_for_use = (try Sqlite.row_int row "graph_ready_for_use" <> 0 with _ -> true)
  ; created_at = (try Some (Sqlite.row_float row "created_at") with _ -> None)
  ; updated_at = (try Some (Sqlite.row_float row "updated_at") with _ -> None)
  ; role = Sqlite.string_option row "role"
  ; invited_by = Sqlite.string_option row "invited_by"
  }

let list_graphs store user_id =
  let statement =
    Sqlite.prepare store.db
      "select g.graph_id, g.graph_name, g.schema_version, g.graph_e2ee, g.graph_ready_for_use, g.created_at, g.updated_at, m.role, m.invited_by from graphs g left join graph_members m on g.graph_id = m.graph_id and m.user_id = ? where g.user_id = ? or m.user_id = ? order by g.updated_at desc"
  in
  Sqlite.all3 statement user_id user_id user_id |> Array.to_list |> List.map row_graph

let graph_name_exists store graph_name user_id =
  let statement = Sqlite.prepare store.db "select graph_id from graphs where graph_name = ? and user_id = ?" in
  match Js.undefinedToOption (Sqlite.get2 statement graph_name user_id) with
  | Some _ -> true
  | None -> false

let rsa_key_pair store user_id =
  let statement = Sqlite.prepare store.db "select public_key, encrypted_private_key from user_rsa_keys where user_id = ?" in
  match Js.undefinedToOption (Sqlite.get1 statement user_id) with
  | None -> None, None
  | Some row -> Sqlite.string_option row "public_key", Sqlite.string_option row "encrypted_private_key"

let rsa_key_pair_exists store user_id =
  match rsa_key_pair store user_id with
  | Some _, Some _ -> true
  | _ -> false

let upsert_graph store ~graph_id ~graph_name ~user_id ~schema_version ~graph_e2ee ~graph_ready_for_use =
  let now = now_ms () in
  let statement =
    Sqlite.prepare store.db
      "insert into graphs (graph_id, graph_name, user_id, schema_version, graph_e2ee, graph_ready_for_use, created_at, updated_at) values (?, ?, ?, ?, ?, ?, ?, ?) on conflict(graph_id) do update set graph_name = excluded.graph_name, user_id = excluded.user_id, schema_version = excluded.schema_version, graph_e2ee = excluded.graph_e2ee, graph_ready_for_use = excluded.graph_ready_for_use, updated_at = excluded.updated_at"
  in
  ignore
    (Sqlite.run8 statement graph_id
       (nullable_string graph_name)
       user_id
       (nullable_string schema_version)
       (if graph_e2ee then 1 else 0)
       (if graph_ready_for_use then 1 else 0)
       now now)

let upsert_member store ~graph_id ~user_id ~role ~invited_by =
  let statement =
    Sqlite.prepare store.db
      "insert into graph_members (user_id, graph_id, role, invited_by, created_at) values (?, ?, ?, ?, ?) on conflict(user_id, graph_id) do update set role = excluded.role, invited_by = excluded.invited_by"
  in
  ignore (Sqlite.run5 statement user_id graph_id role invited_by (now_ms ()))

let has_access store graph_id user_id =
  let statement =
    Sqlite.prepare store.db
      "select graph_id from graphs where graph_id = ? and user_id = ? union select graph_id from graph_members where graph_id = ? and user_id = ?"
  in
  match Js.undefinedToOption (Sqlite.get4 statement graph_id user_id graph_id user_id) with
  | Some _ -> true
  | None -> false

let is_manager store graph_id user_id =
  let statement =
    Sqlite.prepare store.db
      "select graph_id from graphs where graph_id = ? and user_id = ? union select graph_id from graph_members where graph_id = ? and user_id = ? and role = 'manager'"
  in
  match Js.undefinedToOption (Sqlite.get4 statement graph_id user_id graph_id user_id) with
  | Some _ -> true
  | None -> false

type member =
  { user_id : string
  ; member_graph_id : string
  ; role : string
  ; invited_by : string option
  ; member_created_at : float option
  ; email : string option
  ; username : string option
  }

let list_members store graph_id =
  let statement =
    Sqlite.prepare store.db
      "select m.user_id, m.graph_id, m.role, m.invited_by, m.created_at, u.email, u.username from graph_members m left join users u on m.user_id = u.id where m.graph_id = ? order by m.created_at asc"
  in
  Sqlite.all1 statement graph_id
  |> Array.to_list
  |> List.map (fun row ->
       { user_id = Sqlite.row_string row "user_id"
       ; member_graph_id = Sqlite.row_string row "graph_id"
       ; role = Sqlite.row_string row "role"
       ; invited_by = Sqlite.string_option row "invited_by"
       ; member_created_at = (try Some (Sqlite.row_float row "created_at") with _ -> None)
       ; email = Sqlite.string_option row "email"
       ; username = Sqlite.string_option row "username"
       })

let member_role store graph_id user_id =
  let statement = Sqlite.prepare store.db "select role from graph_members where graph_id = ? and user_id = ?" in
  match Js.undefinedToOption (Sqlite.get2 statement graph_id user_id) with
  | Some row -> Sqlite.string_option row "role"
  | None -> None

let update_member_role store graph_id user_id role =
  ignore (Sqlite.run3 (Sqlite.prepare store.db "update graph_members set role = ? where graph_id = ? and user_id = ?") role graph_id user_id)

let delete_member store graph_id user_id =
  ignore (Sqlite.run2 (Sqlite.prepare store.db "delete from graph_members where graph_id = ? and user_id = ?") graph_id user_id)

let delete_graph_metadata store graph_id =
  ignore (Sqlite.run1 (Sqlite.prepare store.db "delete from personal_access_tokens where graph_id = ?") graph_id);
  ignore (Sqlite.run1 (Sqlite.prepare store.db "delete from graph_aes_keys where graph_id = ?") graph_id);
  ignore (Sqlite.run1 (Sqlite.prepare store.db "delete from graph_members where graph_id = ?") graph_id);
  ignore (Sqlite.run1 (Sqlite.prepare store.db "delete from graphs where graph_id = ?") graph_id)

let upsert_user_rsa_keys store user_id public_key encrypted_private_key =
  let now = now_ms () in
  ignore
    (Sqlite.run5
       (Sqlite.prepare store.db
          "insert into user_rsa_keys (user_id, public_key, encrypted_private_key, created_at, updated_at) values (?, ?, ?, ?, ?) on conflict(user_id) do update set public_key = excluded.public_key, encrypted_private_key = excluded.encrypted_private_key, updated_at = excluded.updated_at")
       user_id public_key encrypted_private_key now now)

let rsa_public_key_by_email store email =
  let statement =
    Sqlite.prepare store.db "select k.public_key from user_rsa_keys k left join users u on k.user_id = u.id where u.email = ?"
  in
  match Js.undefinedToOption (Sqlite.get1 statement email) with
  | Some row -> Sqlite.string_option row "public_key"
  | None -> None

let upsert_graph_aes_key store graph_id user_id encrypted_aes_key =
  let now = now_ms () in
  ignore
    (Sqlite.run5
       (Sqlite.prepare store.db
          "insert into graph_aes_keys (graph_id, user_id, encrypted_aes_key, created_at, updated_at) values (?, ?, ?, ?, ?) on conflict(graph_id, user_id) do update set encrypted_aes_key = excluded.encrypted_aes_key, updated_at = excluded.updated_at")
       graph_id user_id encrypted_aes_key now now)

let graph_aes_key store graph_id user_id =
  let statement = Sqlite.prepare store.db "select encrypted_aes_key from graph_aes_keys where graph_id = ? and user_id = ?" in
  match Js.undefinedToOption (Sqlite.get2 statement graph_id user_id) with
  | Some row -> Sqlite.string_option row "encrypted_aes_key"
  | None -> None

let graph_e2ee store graph_id =
  let statement = Sqlite.prepare store.db "select graph_e2ee from graphs where graph_id = ?" in
  match Js.undefinedToOption (Sqlite.get1 statement graph_id) with
  | Some row -> (try Sqlite.row_int row "graph_e2ee" <> 0 with _ -> true)
  | None -> true

let graph_ready_for_use store graph_id =
  let statement = Sqlite.prepare store.db "select graph_ready_for_use from graphs where graph_id = ?" in
  match Js.undefinedToOption (Sqlite.get1 statement graph_id) with
  | Some row -> (try Sqlite.row_int row "graph_ready_for_use" <> 0 with _ -> true)
  | None -> true

let set_graph_ready_for_use store graph_id ready =
  ignore
    (Sqlite.run3
       (Sqlite.prepare store.db "update graphs set graph_ready_for_use = ?, updated_at = ? where graph_id = ?")
       (if ready then 1 else 0)
       (now_ms ())
       graph_id)


type personal_access_token =
  { pat_id : string
  ; pat_user_id : string
  ; pat_graph_id : string
  ; pat_graph_name : string option
  ; token_prefix : string
  ; permission : string
  ; pat_created_at : float
  ; expires_at : float
  }

let personal_access_token_create store ~id ~user_id ~graph_id ~token_hash ~token_prefix ~permission ~created_at ~expires_at =
  ignore
    (Sqlite.run8
       (Sqlite.prepare store.db
          "insert into personal_access_tokens (id, user_id, graph_id, token_hash, token_prefix, permission, created_at, expires_at) values (?, ?, ?, ?, ?, ?, ?, ?)")
       id user_id graph_id token_hash token_prefix permission created_at expires_at)

let row_pat row =
  { pat_id = Sqlite.row_string row "id"
  ; pat_user_id = Sqlite.row_string row "user_id"
  ; pat_graph_id = Sqlite.row_string row "graph_id"
  ; pat_graph_name = Sqlite.string_option row "graph_name"
  ; token_prefix = Sqlite.row_string row "token_prefix"
  ; permission = Sqlite.row_string row "permission"
  ; pat_created_at = (try Sqlite.row_float row "created_at" with _ -> 0.)
  ; expires_at = (try Sqlite.row_float row "expires_at" with _ -> 0.)
  }

let personal_access_tokens_list store user_id =
  let statement =
    Sqlite.prepare store.db
      "select p.id, p.user_id, p.graph_id, g.graph_name, p.token_prefix, p.permission, p.created_at, p.expires_at from personal_access_tokens p left join graphs g on g.graph_id = p.graph_id where p.user_id = ? order by p.created_at desc"
  in
  Sqlite.all1 statement user_id |> Array.to_list |> List.map row_pat

let personal_access_token_delete store id user_id =
  ignore (Sqlite.run2 (Sqlite.prepare store.db "delete from personal_access_tokens where id = ? and user_id = ?") id user_id)

let personal_access_token_by_hash store token_hash =
  let statement =
    Sqlite.prepare store.db
      "select p.id, p.user_id, p.graph_id, null as graph_name, p.token_prefix, p.permission, p.created_at, p.expires_at from personal_access_tokens p where p.token_hash = ?"
  in
  match Js.undefinedToOption (Sqlite.get1 statement token_hash) with
  | Some row -> Some (row_pat row)
  | None -> None

let graph_member_public_keys store graph_id =
  let statement =
    Sqlite.prepare store.db
      "select k.user_id, k.public_key from graph_members m join user_rsa_keys k on k.user_id = m.user_id where m.graph_id = ?"
  in
  Sqlite.all1 statement graph_id
  |> Array.to_list
  |> List.map (fun row -> Sqlite.row_string row "user_id", Sqlite.row_string row "public_key")
