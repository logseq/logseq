(* Only the application-owned bundle enters this evaluator. Package plugins
   continue to use the capability broker and their own bounded runtime. *)
type runtime
external create : unit -> runtime = "logseq_qjs_create"
external load : runtime -> string -> string = "logseq_qjs_eval"
external call : runtime -> string -> string = "logseq_qjs_workspace"

let runtime = lazy (
  let js = create () in
  ignore (load js Core_bundle.source);
  js)

let dispatch request = call (Lazy.force runtime) request
