type claims =
  { sub : string option
  ; email : string option
  ; email_verified : bool
  ; username : string option
  ; name : string option
  ; pat_id : string option
  ; pat_graph_id : string option
  ; scope : string option
  }

let empty_claims =
  { sub = None; email = None; email_verified = false; username = None; name = None; pat_id = None; pat_graph_id = None; scope = None }

let authorization request =
  match Js.Dict.get request.Node_http.headers "authorization" with
  | Some value -> value
  | None ->
    (match Js.Dict.get request.headers "Authorization" with
     | Some value -> value
     | None -> "")

let token_from_request request =
  let value = authorization request in
  if String.length value > 7 && String.sub value 0 7 = "Bearer " then
    Some (String.sub value 7 (String.length value - 7))
  else None

let base64url_decode input =
  let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/" in
  let normalized =
    input
    |> String.map (function '-' -> '+' | '_' -> '/' | c -> c)
  in
  let padding = (4 - (String.length normalized mod 4)) mod 4 in
  let normalized = normalized ^ String.make padding '=' in
  let value_of c = String.index alphabet c in
  let output = Buffer.create (String.length normalized) in
  let rec loop index =
    if index + 3 < String.length normalized then begin
      let a = value_of normalized.[index] in
      let b = value_of normalized.[index + 1] in
      let c = if normalized.[index + 2] = '=' then 0 else value_of normalized.[index + 2] in
      let d = if normalized.[index + 3] = '=' then 0 else value_of normalized.[index + 3] in
      let n = (a lsl 18) lor (b lsl 12) lor (c lsl 6) lor d in
      Buffer.add_char output (Char.chr ((n lsr 16) land 255));
      if normalized.[index + 2] <> '=' then Buffer.add_char output (Char.chr ((n lsr 8) land 255));
      if normalized.[index + 3] <> '=' then Buffer.add_char output (Char.chr (n land 255));
      loop (index + 4)
    end
  in
  try loop 0; Some (Buffer.contents output) with _ -> None

let json_string json key =
  match Js.Json.decodeObject json with
  | None -> None
  | Some object_ ->
    (match Js.Dict.get object_ key with
     | Some value -> Js.Json.decodeString value
     | None -> None)

let json_bool json key =
  match Js.Json.decodeObject json with
  | None -> false
  | Some object_ ->
    (match Js.Dict.get object_ key with
     | Some value ->
       (match Js.Json.decodeBoolean value with
        | Some value -> value
        | None ->
          (match Js.Json.decodeNumber value with
           | Some number -> number <> 0.
           | None -> false))
     | None -> false)

let claims_of_payload payload =
  try
    let json = Js.Json.parseExn payload in
    Some
      { sub = json_string json "sub"
      ; email = json_string json "email"
      ; email_verified = json_bool json "email_verified"
      ; username =
          (match json_string json "preferred_username" with
           | Some _ as value -> value
           | None ->
             (match json_string json "cognito:username" with
              | Some _ as value -> value
              | None -> json_string json "username"))
      ; name = json_string json "name"
      ; pat_id = json_string json "pat_id"
      ; pat_graph_id = json_string json "pat_graph_id"
      ; scope = json_string json "scope"
      }
  with _ -> None

let unsafe_claims token =
  match String.split_on_char '.' token with
  | _ :: payload :: _ ->
    (match base64url_decode payload with
     | Some payload -> claims_of_payload payload
     | None -> None)
  | _ -> None

(* JWT signature verification is intentionally not spoofed here: accepting an
   unverified token is an explicit development mode, matching the existing
   DB_SYNC_ALLOW_UNVERIFIED_JWT_CLAIMS escape hatch. *)

type config =
  { allow_unverified : bool
  ; issuer : string option
  ; client_ids : string list
  ; jwks_url : string option
  }

type crypto_key
type public_key_input
type fetch_response

external public_key_input : key:Js.Json.t -> format:string -> public_key_input = "" [@@mel.obj]
external create_public_key : public_key_input -> crypto_key = "createPublicKey" [@@mel.module "crypto"]
external crypto_verify : string -> Node_buffer.t -> crypto_key -> Node_buffer.t -> bool = "verify" [@@mel.module "crypto"]
external fetch : string -> fetch_response Js.Promise.t = "fetch"
external response_json : fetch_response -> Js.Json.t Js.Promise.t = "json" [@@mel.send]
external promise_then : 'a Js.Promise.t -> (('a -> unit)[@u]) -> unit = "then" [@@mel.send]
external promise_catch : 'a Js.Promise.t -> ((exn -> unit)[@u]) -> unit = "catch" [@@mel.send]

let jwks_keys : (string * Js.Json.t) list ref = ref []

let json_number json key =
  match Js.Json.decodeObject json with
  | None -> None
  | Some object_ ->
    (match Js.Dict.get object_ key with
     | Some value -> Js.Json.decodeNumber value
     | None -> None)

let cache_jwks json =
  match Js.Json.decodeObject json with
  | None -> ()
  | Some object_ ->
    match Js.Dict.get object_ "keys" with
    | Some keys_json ->
      (match Js.Json.decodeArray keys_json with
       | Some keys ->
         jwks_keys :=
           keys
           |> Array.to_list
           |> List.filter_map (fun key_json ->
                match json_string key_json "kid" with
                | Some kid -> Some (kid, key_json)
                | None -> None)
       | None -> ())
    | None -> ()

let start_jwks_refresh url =
  let request = fetch url in
  promise_then request (fun[@u] response ->
      let json_promise = response_json response in
      promise_then json_promise (fun[@u] json -> cache_jwks json);
      promise_catch json_promise (fun[@u] _ -> ()));
  promise_catch request (fun[@u] _ -> ())

let split_token token = String.split_on_char '.' token

let decode_json_part part =
  match base64url_decode part with
  | None -> None
  | Some text -> (try Some (Js.Json.parseExn text) with _ -> None)

let client_allowed config payload =
  let client_id =
    match json_string payload "aud" with
    | Some _ as value -> value
    | None -> json_string payload "client_id"
  in
  match client_id with
  | Some client_id -> List.mem client_id config.client_ids
  | None -> false

let unexpired payload =
  match json_number payload "exp" with
  | Some exp -> exp > Js.Date.now () /. 1000.
  | None -> true

let ( let* ) value f = Option.bind value f

let verified_claims config token =
  match config.issuer, config.jwks_url, split_token token with
  | Some issuer, Some _, [ header_part; payload_part; signature_part ] ->
    let* header = decode_json_part header_part in
    let* payload = decode_json_part payload_part in
    let payload_valid =
      json_string payload "iss" = Some issuer
      && client_allowed config payload
      && unexpired payload
    in
    if not payload_valid then None
    else begin
      let* kid = json_string header "kid" in
      let* jwk = List.assoc_opt kid !jwks_keys in
      let* payload_text = base64url_decode payload_part in
      let* signature_text = base64url_decode signature_part in
      try
        let key = create_public_key (public_key_input ~key:jwk ~format:"jwk") in
        let data = Node_buffer.from_string (header_part ^ "." ^ payload_part) in
        let signature = Node_buffer.from_binary_string signature_text in
        if crypto_verify "RSA-SHA256" data key signature then claims_of_payload payload_text else None
      with _ -> None
    end
  | _ -> None

let claims_from_token config token =
  match verified_claims config token with
  | Some _ as claims -> claims
  | None -> if config.allow_unverified then unsafe_claims token else None

let claims_from_config config request =
  match token_from_request request with
  | None -> None
  | Some token -> claims_from_token config token


let claims_from_request ~allow_unverified request =
  claims_from_config
    { allow_unverified; issuer = None; client_ids = []; jwks_url = None }
    request
