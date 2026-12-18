(* frontend.handler.user — :thread-api/ensure-id&access-token.
   The cljs endpoint runs on the main thread where token refresh goes
   through Cognito (<refresh-id-token&access-token); the worker-side port
   refreshes through the sync-auth OAuth path (sync_auth.ml). Returns
   {:id-token} and raises
   {:type :expired-token} when the token is still missing/expired after
   a refresh attempt. *)

open Db_worker_effect.Infix


let id_token () : string option =
  match Worker_state.state_get "auth/id-token" with
  | Some (Wire.String s) when s <> "" -> Some s
  | _ -> None

(* parse-jwt :exp — JWT exp is seconds; normalized to epoch_ms like cljs
   handler.user does (:exp * 1000). *)
let jwt_exp_ms (token : string) : Time.epoch_ms option =
  Option.map (fun s -> Time.epoch_ms_of_float (s *. 1000.))
    (Sync_util.jwt_exp token)

(* handler.user/almost-expired? — exp < now + 1h *)
let almost_expired_or_expired (token : string option) : bool =
  match token with
  | Some t ->
      (match jwt_exp_ms t with
       | Some exp_ms ->
         Time.compare_epoch_ms exp_ms
           (Time.epoch_ms_of_float (Sync_state.time_ms () +. 3_600_000.))
         < 0
       | None -> true)
  | None -> true

let expired (token : string option) : bool =
  match token with
  | Some t ->
      (match jwt_exp_ms t with
       | Some exp_ms ->
         Time.compare_epoch_ms exp_ms
           (Time.epoch_ms_of_float (Sync_state.time_ms ()))
         <= 0
       | None -> true)
  | None -> true

(* merge refreshed tokens into app state, like sync-auth resolve-ws-token *)
let merge_tokens new_id_token access_token =
  let pairs =
    (Wire.keyword "auth/id-token", Wire.String new_id_token)
    :: (match access_token with
        | Some a -> [ (Wire.keyword "auth/access-token", Wire.String a) ]
        | None -> [])
  in
  Sync_state.with_graph_access (fun () -> Worker_state.merge_state (Wire.Map pairs))

(* handler.user/<ensure-id&access-token! *)
let ensure_id_and_access_token () : unit Db_worker_effect.t =
  if almost_expired_or_expired (id_token ()) then begin
    let refresh_token = Sync_auth.state_string "auth/refresh-token" in
    Sync_auth.refresh_id_and_access_token ()
    >>= fun (new_id, new_access) ->
    if Sync_auth.state_string "auth/refresh-token" <> refresh_token then
      raise
        (Dispatcher.Exn_info
           ( "auth session changed during token refresh"
           , [ (Wire.keyword "type", Wire.keyword "expired-token") ] ));
    (match new_id with
     | Some t -> merge_tokens t new_access
     | None -> ());
    if expired (id_token ()) then
      raise
        (Dispatcher.Exn_info
           ( "empty or expired token and refresh failed"
           , [ (Wire.keyword "type", Wire.keyword "expired-token") ] ))
    else Db_worker_effect.pure ()
  end
  else Db_worker_effect.pure ()

(* Accept the UI auth state with the request so it is merged before checking
   the token, without a separate RPC that could interleave with another session. *)
let register_ensure_id_and_access_token () =
  Dispatcher.register "thread-api/ensure-id&access-token" (fun args ->
      (match args with
       | [ Wire.Map fields ] | [ Wire.String _; Wire.Map fields ] ->
           Sync_client.merge_app_state fields
       | _ -> invalid_arg "ensure-id&access-token: expected auth state");
      ensure_id_and_access_token () >>= fun () ->
      Db_worker_effect.pure
        (Wire.Map
           [ ( Wire.keyword "id-token"
             , match id_token () with
               | Some t -> Wire.String t
               | None -> Wire.Nil ) ]))

let init () =
  register_ensure_id_and_access_token ()
