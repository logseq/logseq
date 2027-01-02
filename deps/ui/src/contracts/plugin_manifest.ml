(* Portable plugin manifest (manifest.json) validation.

   A portable plugin package is a directory containing:
     manifest.json — declarative metadata validated here
     <main>        — a single DOM-free ESM bundle (default "main.js")

   The manifest declares the capabilities the plugin asks for. Unknown
   capabilities, malformed fields and unknown top-level keys are hard
   errors: a package that cannot state what it needs is never loaded.
   Validation is pure and portable (byte/native/melange); filesystem
   access belongs to the platform package store. *)

type error =
  | Not_an_object
  | Unknown_keys of string list
  | Missing_field of string
  | Invalid_field of string
  | Invalid_id of string
  | Invalid_main of string
  | Unknown_capability of string
  | Duplicate_capability of string
  | Version_not_supported of string

type kind =
  | Headless
  | Webview of { entry : string }
  | Theme of { entry : string }

(* asset types the plugin owns: the host routes asset blocks with these
   extensions to the plugin (edit/preview) and, when slash creation is
   declared, injects the creation command — the host itself knows nothing
   about concrete asset types *)
type asset_type = {
  asset_ext : string;
  asset_slash : string option;
  asset_slash_desc : string option;
}

type t = {
  id : string;
  name : string;
  version : string;
  main : string;
  kind : kind;
  capabilities : Plugin_protocol.capability list;
  description : string option;
  author : string option;
  settings_schema : Json.t option;
  min_host_version : string option;
  asset_types : asset_type list;
  renderers : string list;
  raw : Json.t;
}

let error_name = function
  | Not_an_object -> "manifest:not-an-object"
  | Unknown_keys _ -> "manifest:unknown-keys"
  | Missing_field f -> "manifest:missing-" ^ f
  | Invalid_field f -> "manifest:invalid-" ^ f
  | Invalid_id _ -> "manifest:invalid-id"
  | Invalid_main _ -> "manifest:invalid-main"
  | Unknown_capability c -> "manifest:unknown-capability:" ^ c
  | Duplicate_capability c -> "manifest:duplicate-capability:" ^ c
  | Version_not_supported _ -> "manifest:version-not-supported"

let known_keys =
  [ "id"; "name"; "version"; "main"; "capabilities"; "description"
  ; "author"; "settings"; "minHostVersion"; "kind"; "entry"; "assetTypes"; "network"; "localServices"; "renderers" ]

(* Ids are lowercase reverse-dns-ish tokens: letters, digits, '-', '_',
   '.', 1-128 chars, no leading/trailing separator. They become
   filesystem segments, so '/' , '\\' and '..' are impossible by
   construction. *)
let valid_id s =
  let n = String.length s in
  n >= 1 && n <= 128
  && (let sep c = c = '-' || c = '_' || c = '.' in
      not (sep s.[0]) && not (sep s.[n - 1])
      && String.for_all
           (fun c ->
              (c >= 'a' && c <= 'z')
              || (c >= '0' && c <= '9')
              || c = '-' || c = '_' || c = '.')
           s)

let valid_main s =
  let n = String.length s in
  n >= 1 && n <= 256
  && not (String.length s >= 1 && s.[0] = '/')
  && not (String.exists (fun c -> c = '\\') s)
  && List.for_all
       (fun seg -> seg <> "" && seg <> "." && seg <> "..")
       (String.split_on_char '/' s)

let capability_of_string = function
  | "editor-read" -> Some Plugin_protocol.Editor_read
  | "editor-command" -> Some Plugin_protocol.Editor_command
  | "graph-read" -> Some Plugin_protocol.Graph_read
  | "db-query" -> Some Plugin_protocol.Db_query
  | "graph-write" -> Some Plugin_protocol.Graph_write
  | "assets" -> Some Plugin_protocol.Assets
  | "local-services" -> Some (Plugin_protocol.Local_services { commands = []; sockets = []; imports = []; exports = []; source_hash = None })
  | "network" -> Some (Plugin_protocol.Network { Plugin_protocol.network_domains = []; network_private = false })
  | _ -> None

let capability_to_string = function
  | Plugin_protocol.Editor_read -> "editor-read"
  | Plugin_protocol.Editor_command -> "editor-command"
  | Plugin_protocol.Graph_read -> "graph-read"
  | Plugin_protocol.Db_query -> "db-query"
  | Plugin_protocol.Graph_write -> "graph-write"
  | Plugin_protocol.Assets -> "assets"
  | Plugin_protocol.Network _ -> "network"
  | Plugin_protocol.Local_services _ -> "local-services"

let required_string json key =
  match Json.get key json with
  | Some (Json.String s) when s <> "" -> Ok s
  | Some _ -> Error (Invalid_field key)
  | None -> Error (Missing_field key)

let optional_string json key =
  match Json.get key json with
  | None | Some Json.Null -> Ok None
  | Some (Json.String s) -> Ok (Some s)
  | Some _ -> Error (Invalid_field key)

let parse_capabilities json =
  match Json.get "capabilities" json with
  | None -> Ok []
  | Some (Json.Array items) ->
      let rec loop acc seen i =
        if i >= Array.length items then Ok (List.rev acc)
        else
          match items.(i) with
          | Json.String name -> (
              match capability_of_string name with
              | None -> Error (Unknown_capability name)
              | Some cap ->
                  if List.mem cap seen then Error (Duplicate_capability name)
                  else loop (cap :: acc) (cap :: seen) (i + 1))
          | _ -> Error (Invalid_field "capabilities")
      in
      loop [] [] 0
  | Some _ -> Error (Invalid_field "capabilities")

(* Package labels can contain prerelease tags. Host requirements are numeric. *)
let valid_version s =
  s <> ""
  && String.length s <= 64
  && String.for_all (fun c -> (c >= '0' && c <= '9') || c = '.' || c = '-' || (c >= 'a' && c <= 'z')) s

let host_release text =
  let component s =
    if s <> "" && String.length s <= 9 && String.for_all (function '0'..'9' -> true | _ -> false) s
    then int_of_string_opt s else None in
  match List.map component (String.split_on_char '.' text) with
  | [Some a; Some b] -> Some (a, b, 0)
  | [Some a; Some b; Some c] -> Some (a, b, c)
  | _ -> None

let check_host ~version manifest =
  match manifest.min_host_version with
  | None -> Ok manifest
  | Some minimum ->
      match host_release minimum, host_release version with
      | Some required, Some host when host >= required -> Ok manifest
      | None, _ -> Error (Invalid_field "minHostVersion")
      | _ -> Error (Version_not_supported minimum)

let valid_ext s =
  let n = String.length s in
  n >= 1 && n <= 16
  && String.for_all
       (fun c -> (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9'))
       s

let parse_create c =
  let ( let* ) = Result.bind in
  let* slash =
    match Json.get "slash" c with
    | Some (Json.String s) when s <> "" -> Ok s
    | Some _ -> Error (Invalid_field "assetTypes.create.slash")
    | None -> Error (Missing_field "assetTypes.create.slash")
  in
  let* desc =
    match Json.get "description" c with
    | None | Some Json.Null -> Ok None
    | Some (Json.String d) -> Ok (Some d)
    | Some _ -> Error (Invalid_field "assetTypes.create.description")
  in
  Ok (slash, desc)

let parse_asset_type item =
  let ( let* ) = Result.bind in
  let* ext =
    match Json.get "ext" item with
    | Some (Json.String s) when valid_ext s -> Ok s
    | Some _ -> Error (Invalid_field "assetTypes.ext")
    | None -> Error (Missing_field "assetTypes.ext")
  in
  match Json.get "create" item with
  | None | Some Json.Null ->
      Ok { asset_ext = ext; asset_slash = None; asset_slash_desc = None }
  | Some c ->
      let* slash, desc = parse_create c in
      Ok { asset_ext = ext; asset_slash = Some slash; asset_slash_desc = desc }

let parse_asset_types json =
  match Json.get "assetTypes" json with
  | None | Some Json.Null -> Ok []
  | Some (Json.Array items) ->
      let rec loop acc i =
        if i >= Array.length items then Ok (List.rev acc)
        else
          match parse_asset_type items.(i) with
          | Error e -> Error e
          | Ok at -> loop (at :: acc) (i + 1)
      in
      loop [] 0
  | Some _ -> Error (Invalid_field "assetTypes")

let valid_renderer_token token =
  let body = if String.length token > 0 && token.[0] = ':' then String.sub token 1 (String.length token - 1) else token in
  String.length body >= 1 && String.length body <= 64
  && String.for_all (fun c -> (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c = '-' || c = '_') body

let parse_renderers json =
  match Json.get "renderers" json with
  | None | Some Json.Null -> Ok []
  | Some (Json.Array entries) when Array.length entries <= 16 ->
      let rec loop acc i =
        if i >= Array.length entries then Ok (List.rev acc)
        else match entries.(i) with
        | Json.String token when valid_renderer_token token -> loop (token :: acc) (i + 1)
        | _ -> Error (Invalid_field "renderers")
      in
      loop [] 0
  | Some _ -> Error (Invalid_field "renderers")


let validate json =
  match Json.as_object json with
  | None -> Error Not_an_object
  | Some kvs ->
      let unknown =
        List.filter_map
          (fun (k, _) -> if List.mem k known_keys then None else Some k)
          kvs
      in
      if unknown <> [] then Error (Unknown_keys unknown)
      else
        let ( let* ) = Result.bind in
        let* id = required_string json "id" in
        if not (valid_id id) then Error (Invalid_id id)
        else
          let* name = required_string json "name" in
          let* version = required_string json "version" in
          if not (valid_version version) then Error (Invalid_field "version")
          else
            let* kind =
              let entry_or default =
                match Json.get "entry" json with
                | None -> Ok default
                | Some (Json.String s) when s <> "" && valid_main s -> Ok s
                | Some (Json.String _) -> Error (Invalid_field "entry")
                | Some _ -> Error (Invalid_field "entry")
              in
              match Json.get "kind" json with
              | None | Some (Json.String "headless") -> Ok Headless
              | Some (Json.String "webview") -> (
                  match entry_or "index.html" with
                  | Ok entry -> Ok (Webview { entry })
                  | Error error -> Error error)
              | Some (Json.String "theme") -> (
                  match entry_or "theme.json" with
                  | Ok entry -> Ok (Theme { entry })
                  | Error error -> Error error)
              | Some (Json.String _) -> Error (Invalid_field "kind")
              | Some _ -> Error (Invalid_field "kind")
            in
            let* capabilities = parse_capabilities json in
            let* capabilities =
              let wants_network = List.exists (function Plugin_protocol.Network _ -> true | _ -> false) capabilities in
              let parse_network () =
                match Json.get "network" json with
                | Some (Json.Object fields)
                  when List.for_all (fun (key, _) -> key = "domains" || key = "privateNetwork") fields -> (
                    let object_value = Json.Object fields in
                    let private_network =
                      match Json.get "privateNetwork" object_value with
                      | None -> Some false
                      | Some (Json.Bool value) -> Some value
                      | Some _ -> None
                    in
                    match Json.get "domains" object_value, private_network with
                    | Some (Json.Array domains), Some network_private
                      when Array.length domains >= 1 && Array.length domains <= 32
                           && Array.for_all (function Json.String domain -> Plugin_protocol.valid_network_domain domain | _ -> false) domains ->
                        Ok
                          { Plugin_protocol.network_domains =
                              List.map (function Json.String domain -> String.lowercase_ascii domain | _ -> assert false)
                                (Array.to_list domains)
                          ; network_private
                          }
                    | _ -> Error (Invalid_field "network"))
                | _ -> Error (Invalid_field "network")
              in
              match wants_network, Json.get "network" json with
              | true, _ ->
                  Result.map
                    (fun network ->
                      List.map (function Plugin_protocol.Network _ -> Plugin_protocol.Network network | capability -> capability)
                        capabilities)
                    (parse_network ())
              | false, None -> Ok capabilities
              | false, Some _ -> Error (Invalid_field "network")
            in
            let* capabilities =
              let requested = List.exists (function Plugin_protocol.Local_services _ -> true | _ -> false) capabilities in
              let invalid = Error (Invalid_field "localServices") in
              match requested, kind, Json.get "localServices" json with
              | false, _, None -> Ok capabilities
              | true, Headless, Some (Json.Object fields)
                when List.for_all (fun (key, _) -> key = "commands" || key = "sockets" || key = "imports" || key = "exports") fields ->
                  let items key valid =
                    match List.assoc_opt key fields with
                    | None -> Ok []
                    | Some (Json.Array xs) when Array.length xs <= 32 &&
                        Array.for_all (function Json.String s -> valid s | _ -> false) xs ->
                        Ok (Array.to_list (Array.map (function Json.String s -> s | _ -> assert false) xs))
                    | _ -> invalid
                  in
                  let* commands = items "commands" Plugin_protocol.valid_command in
                  let* sockets = items "sockets" Plugin_protocol.valid_socket_url in
                  let* imports = items "imports" Plugin_protocol.valid_service_method in
                  let* exports = items "exports" (fun name ->
                    String.starts_with ~prefix:(id ^ "/") name &&
                    Plugin_protocol.valid_service_method name) in
                  if commands = [] && sockets = [] && imports = [] && exports = [] then invalid
                  else Ok (List.map (function
                    | Plugin_protocol.Local_services _ ->
                        Plugin_protocol.Local_services { commands; sockets; imports; exports; source_hash = None }
                    | other -> other) capabilities)
              | _ -> invalid
            in
            let* main =
              match kind with
              | Theme _ ->
                  if Json.get "main" json <> None then Error (Invalid_field "main")
                  else if Json.get "capabilities" json <> None && capabilities <> [] then
                    Error (Invalid_field "capabilities")
                  else Ok ""
              | Headless | Webview _ -> (
                  match Json.get "main" json with
                  | None -> Ok "main.js"
                  | Some (Json.String s) -> Ok s
                  | Some _ -> Error (Invalid_field "main"))
            in
            if main <> "" && not (valid_main main) then Error (Invalid_main main)
            else
              let* description = optional_string json "description" in
              let* author = optional_string json "author" in
              let* min_host_version = optional_string json "minHostVersion" in
              let* renderers = parse_renderers json in
              let settings_schema = Json.get "settings" json in
              let* asset_types = parse_asset_types json in
              Ok {
                id; name; version; main; kind; capabilities;
                description; author; settings_schema; min_host_version;
                asset_types; renderers; raw = json;
              }

(* editor_command implies command-mode loading; graph_write without it
   is meaningless in the current protocol (writes only execute inside
   command invocations), so the store rejects that combination at load
   time rather than silently granting a no-op. *)
let load_mode t =
  if List.mem Plugin_protocol.Editor_command t.capabilities then `commands
  else `read_only

let renderers t = t.renderers
