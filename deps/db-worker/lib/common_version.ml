(* logseq.common.version — build metadata. cljs goog-define
   BUILD_TIME/REVISION become env lookups here (same convention as
   sync_util's LOGSEQ_BUILD_REVISION), with compile-time defaults
   registered by native entrypoints. *)

let default_build_time = ref "unknown"
let default_revision = ref "dev"

let set_defaults ~build_time ~revision =
  if not (String.equal build_time "") then default_build_time := build_time;
  if not (String.equal revision "") then default_revision := revision

let non_empty_env name =
  match Runtime_env.env name with
  | Some v when not (String.equal v "") -> Some v
  | _ -> None

let build_time () =
  match non_empty_env "LOGSEQ_BUILD_TIME" with
  | Some t -> t
  | None -> !default_build_time

let revision () =
  match non_empty_env "LOGSEQ_BUILD_REVISION" with
  | Some r -> r
  | None -> !default_revision

let format_version () =
  "Build time: " ^ build_time () ^ "\nRevision: " ^ revision ()
