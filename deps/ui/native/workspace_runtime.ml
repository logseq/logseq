(* Only the application-owned bundle enters this evaluator. Package plugins
   continue to use the capability broker and their own bounded runtime. *)
type runtime
external create : unit -> runtime = "logseq_qjs_create"
external load : runtime -> string -> string = "logseq_qjs_eval"
external call : runtime -> string -> string = "logseq_qjs_workspace"

let runtime source = lazy (
  let js = create () in
  ignore (load js source);
  js)

let layout = runtime Layout_bundle.source
let sidebar = runtime Sidebar_bundle.source
let flashcards = runtime Flashcards_bundle.source

let invoke runtime request = call (Lazy.force runtime) request
