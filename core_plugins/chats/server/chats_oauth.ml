module Http = Logseq_native_http.Http_server
open Chats_core

let issuer = "https://auth.openai.com"
let resource = "https://api.openai.com/v1"
let token_endpoint = issuer ^ "/api/accounts/oauth/token"
let direct = "chatgpt.tokens.use.direct"
let dynamic = "dynamic_agent_client"

type account = {
  client: string;
  scope: string;
  access: string;
  refresh: string option;
  expires: float;
}

type grant = {
  code: string;
  grant_client: string;
  redirect_uri: string;
}

type callback_result =
  | Code of grant
  | Failed of string

let has_direct scope = List.exists ((=) direct) (String.split_on_char ' ' scope)

let optional_text key obj =
  match get key obj with
  | `Null -> None
  | _ -> (match str key obj with "" -> None | value -> Some value)

let number = function
  | `Int n -> float_of_int n
  | `Float n -> n
  | `Intlit s -> float_of_string s
  | _ -> invalid_arg "number"

let finite = Float.is_finite

let decode_base64url s =
  Base64.decode_exn ~pad:false ~alphabet:Base64.uri_safe_alphabet s

let encode_base64url s =
  Base64.encode_string ~pad:false ~alphabet:Base64.uri_safe_alphabet s

let sha256_base64url s =
  encode_base64url Digestif.SHA256.(to_raw_string (digest_string s))

let json_part part =
  try
    let raw = decode_base64url part in
    check (String.is_valid_utf_8 raw) "sign-in-identity";
    Yojson.Safe.from_string raw
  with
  | Problem _ as error -> raise error
  | _ -> raise (Problem "sign-in-identity")

let z_of_be = Mirage_crypto_pk.Z_extra.of_octets_be

let verify_rs256 jwk ~signed ~signature =
  try
    let field key = match get key jwk with
      | `String value -> decode_base64url value
      | _ -> raise Exit
    in
    match Mirage_crypto_pk.Rsa.pub ~e:(z_of_be (field "e")) ~n:(z_of_be (field "n")) with
    | Error _ -> false
    | Ok key ->
        Mirage_crypto_pk.Rsa.PKCS1.verify
          ~hashp:(function `SHA256 -> true | _ -> false)
          ~key ~signature (`Message signed)
  with _ -> false

let identity job token client nonce =
  let invalid () = raise (Problem "sign-in-identity") in
  let valid condition = check condition "sign-in-identity" in
  match String.split_on_char '.' token with
  | [head; payload; signature] ->
      let header = json_part head and id = json_part payload in
      let kid = match get "kid" header with
        | `String value when value <> "" -> value
        | _ -> invalid ()
      in
      valid (get "alg" header = `String "RS256");
      let jwks = request job (issuer ^ "/.well-known/jwks.json") in
      let keys = match get "keys" jwks with
        | `List values -> values
        | _ -> invalid ()
      in
      let usable key =
        get "kid" key = `String kid && get "kty" key = `String "RSA" &&
        (match get "use" key with `Null | `String "sig" -> true | _ -> false) &&
        (match get "alg" key with `Null | `String "RS256" -> true | _ -> false)
      in
      let verified = match List.find_opt usable keys with
        | None -> false
        | Some key -> (
            try verify_rs256 key ~signed:(head ^ "." ^ payload) ~signature:(decode_base64url signature)
            with _ -> false)
      in
      valid verified;
      let text key = match get key id with
        | `String value -> value
        | _ -> invalid ()
      in
      let sub = text "sub" in
      let audience = match get "aud" id with
        | `String value -> [value]
        | `List values -> List.map (function `String value -> value | _ -> invalid ()) values
        | _ -> invalid ()
      in
      let azp = get "azp" id in
      let azp_absent = match azp with `Null | `String "" -> true | _ -> false in
      let num key =
        try number (get key id) with _ -> invalid ()
      in
      let exp = num "exp" and iat = num "iat" in
      let nbf = match get "nbf" id with
        | `Null -> None
        | value -> (try Some (number value) with _ -> invalid ())
      in
      valid (sub <> "" && text "iss" = issuer && List.mem client audience &&
        ((List.length audience = 1 && azp_absent) || azp = `String client) &&
        text "nonce" = nonce && finite exp && finite iat &&
        Option.for_all finite nbf);
      let now = Unix.gettimeofday () in
      check (exp > now && iat <= now +. 60. && Option.value nbf ~default:neg_infinity <= now) "sign-in-clock";
      sub
  | _ -> invalid ()

let token_request job ~exchange params =
  request job ~exchange ~form:(("resource", resource) :: params) token_endpoint

let numeric_field key json =
  try number (get key json) with _ -> 0.

let session client tokens previous =
  let failure = if previous = None then "sign-in-exchange" else "auth" in
  let text key = match get key tokens with
    | `Null -> None
    | `String value -> Some value
    | _ -> raise (Problem failure)
  in
  let scope = match text "scope" with
    | Some value -> value
    | None -> (match previous with Some account -> account.scope | None -> "")
  in
  check (has_direct scope) "plan";
  let access = match text "access_token" with
    | Some value -> value
    | None -> ""
  in
  let expires_in = numeric_field "expires_in" tokens in
  check (access <> "" && expires_in > 0.) failure;
  let refresh_token = match text "refresh_token" with
    | Some _ as value -> value
    | None -> Option.bind previous (fun account -> account.refresh)
  in
  {client; scope; access; refresh=refresh_token; expires=Unix.gettimeofday () +. expires_in}

let query_value uri key = Uri.get_query_param uri key
let query_present uri key = List.mem_assoc key (Uri.query uri)

let rec authorize job ~retry cmd send =
  poll job;
  let host = str "host" cmd in
  let client = optional_text "client" cmd in
  let subject = optional_text "subject" cmd in
  let callback_text = str "callbackText" cmd
  and failure_text = str "failureText" cmd
  and plan_text = str "planText" cmd in
  let reconsent = get "reconsent" cmd = `Bool true in
  let state = random 32 and nonce = random 32 and verifier = random 32 in
  let lock = Mutex.create () in
  let used = ref false in
  let outcome = ref None in
  let complete value = Mutex.protect lock (fun () -> if !outcome = None then outcome := Some value) in
  let bad_request res =
    Http.write_head res ~status:400 ~headers:["Connection", "close"];
    Http.res_end res
  in
  let server_cell = ref None in
  let server = Http.create ~max_body_bytes:1024 (fun req res ->
    let uri = Uri.of_string (Http.req_url req) in
    let headers = Http.req_headers req in
    let origin = Option.bind !server_cell Http.address_port
      |> Option.map (fun port -> "127.0.0.1:" ^ string_of_int port) in
    let shaped = Http.req_method req = "GET" &&
      Option.is_some origin && Http.header_lookup headers "host" = origin &&
      Uri.path uri = "/auth/callback" && query_value uri "state" = Some state
    in
    let fresh = Mutex.protect lock (fun () ->
      if !used || not shaped then false else (used := true; true))
    in
    if not fresh then bad_request res
    else (
      let code = query_value uri "code" in
      let issued = match query_value uri "client_id" with
        | Some value -> Some value
        | None -> client
      in
      let denied = query_value uri "error" = Some "access_denied" in
      let failed = query_present uri "error" ||
        (match code with Some value -> value = "" | None -> true) ||
        (match issued with None -> true | Some value -> value = "" || value = dynamic ||
          (match client with Some expected -> expected <> value | None -> false))
      in
      let status = if failed then 400 else 200 in
      let text = if not failed then callback_text else if denied then plan_text else failure_text in
      Http.write_head res ~status ~headers:[
        "Content-Type", "text/plain; charset=utf-8";
        "Cache-Control", "no-store";
        "Referrer-Policy", "no-referrer";
        "Connection", "close";
      ];
      Http.write res text;
      Http.res_end res;
      if failed then complete (Failed (if denied then "plan" else "auth"))
      else complete (Code {code=Option.get code; grant_client=Option.get issued; redirect_uri="http://" ^ Option.get origin ^ "/auth/callback"})))
  in
  server_cell := Some server;
  let close () = Http.close server in
  let port = match Http.listen server ~port:0 ~host:"127.0.0.1" with
    | Ok port -> port
    | Error _ -> raise (Problem "network")
  in
  let result = Fun.protect ~finally:close (fun () ->
    let origin = "127.0.0.1:" ^ string_of_int port in
    let redirect_uri = "http://" ^ origin ^ "/auth/callback" in
    let query =
      ["client_id", [Option.value client ~default:dynamic]] @
      (if client = None then ["agent_name_hint", ["Logseq"]] else []) @
      (if client <> None && reconsent then ["prompt", ["consent"]] else []) @
      ["ext_agent_host_id", [host];
       "response_type", ["code"];
       "resource", [resource];
       "redirect_uri", [redirect_uri];
       "scope", ["openid profile email offline_access resource.invoke " ^ direct];
       "nonce", [nonce];
       "state", [state];
       "code_challenge_method", ["S256"];
       "code_challenge", [sha256_base64url verifier]]
    in
    let url = Uri.to_string (Uri.make ~scheme:"https" ~host:"auth.openai.com"
      ~path:"/api/accounts/authorize" ~query ()) in
    send ["type", `String "open"; "url", `String url];
    let rec wait () =
      poll job;
      match Mutex.protect lock (fun () -> !outcome) with
      | Some result -> result
      | None -> Thread.delay 0.025; wait ()
    in
    wait ()) in
  match result with
  | Failed reason -> raise (Problem reason)
  | Code grant ->
      (* The provider has already registered this client, even if exchange fails. *)
      if client = None then
        send ["type", `String "clientIssued"; "client", `String grant.grant_client];
      match token_request job ~exchange:true [
        "grant_type", "authorization_code";
        "client_id", grant.grant_client;
        "code", grant.code;
        "redirect_uri", grant.redirect_uri;
        "code_verifier", verifier;
      ] with
      | exception Invalid_grant when retry ->
          let fields = Yojson.Safe.Util.to_assoc cmd |> List.remove_assoc "client" in
          authorize job ~retry:false (`Assoc (("client", `String grant.grant_client) :: fields)) send
      | tokens ->
          let id_token = match get "id_token" tokens with
            | `String value -> value
            | _ -> raise (Problem "sign-in-identity") in
          let sub = identity job id_token grant.grant_client nonce in
          check (subject = None || subject = Some sub) "sign-in-account";
          let direct = match get "scope" tokens with `String scope -> has_direct scope | _ -> false in
          send ["type", `String "registration"; "client", `String grant.grant_client;
                "subject", `String sub; "reconsent", `Bool (not direct)];
          session grant.grant_client tokens None

let refresh job account =
  if Unix.gettimeofday () +. 60. < account.expires then account
  else match account.refresh with
    | None | Some "" -> raise (Problem "auth")
    | Some refresh_token ->
        let tokens = token_request job ~exchange:false [
          "grant_type", "refresh_token";
          "client_id", account.client;
          "refresh_token", refresh_token;
        ] in
        session account.client tokens (Some account)

let revoke job account =
  match account.refresh with
  | None | Some "" -> ()
  | Some refresh_token ->
      let info = request job (issuer ^ "/.well-known/openid-configuration") in
      let url = str "revocation_endpoint" info in
      let uri = Uri.of_string url in
      let secure = Uri.scheme uri = Some "https" &&
        (match Uri.host uri with Some host -> String.lowercase_ascii host = "auth.openai.com" | None -> false) &&
        (match Uri.port uri with None | Some 443 -> true | _ -> false)
      in
      check secure "auth";
      ignore (request job ~form:[
        "token", refresh_token;
        "token_type_hint", "refresh_token";
        "client_id", account.client;
      ] url)
