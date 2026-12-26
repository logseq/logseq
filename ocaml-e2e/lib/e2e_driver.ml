(** Platform-neutral driver surface for shared end-to-end scenarios.

    Scenarios in this layer must not know whether they are running against
    the web DOM or the native retained UI tree.  The operations are
    intentionally small and product-shaped; platform adapters hide the
    transport (Playwright, native test control, or a focused real-input
    smoke driver). *)

type block_node =
  { content : string
  ; children : block_node list
  }

type query_view = Table | List | Gallery

let query_view_label = function
  | Table -> "Table View"
  | List -> "List View"
  | Gallery -> "Gallery View"

let query_result_count_label count =
  Printf.sprintf "Live query (%d)" count

type t =
  { new_page : unit -> unit Js.Promise.t
  ; current_page_name : unit -> string Js.Promise.t
  ; open_page_reference : string -> unit Js.Promise.t
  ; history_back : unit -> unit Js.Promise.t
  ; history_forward : unit -> unit Js.Promise.t
  ; restart_app : unit -> unit Js.Promise.t
  ; export_current_page_edn : unit -> string Js.Promise.t
  ; import_edn : string -> unit Js.Promise.t
  ; insert_block_reference : block_text:string -> unit Js.Promise.t
  ; wait_for_block_reference : block_text:string -> unit Js.Promise.t
  ; wait_for_linked_reference : block_text:string -> unit Js.Promise.t
  ; set_text_property : name:string -> value:string -> unit Js.Promise.t
  ; wait_for_text_property : value:string -> unit Js.Promise.t
  ; wait_for_tagged_object : block_text:string -> unit Js.Promise.t
  ; open_block : block_text:string -> unit Js.Promise.t
  ; add_query_text_filter : string -> unit Js.Promise.t
  ; set_query_view : query_view -> unit Js.Promise.t
  ; wait_for_query_results : view:query_view -> string list -> unit Js.Promise.t
  ; run_slash_command : string -> unit Js.Promise.t
  ; submit_link : url:string -> label:string -> unit Js.Promise.t
  ; open_last_block : unit -> unit Js.Promise.t
  ; new_blocks : string list -> unit Js.Promise.t
  ; input_text : string -> unit Js.Promise.t
  ; press_key : string -> unit Js.Promise.t
  ; indent : unit -> unit Js.Promise.t
  ; outdent : unit -> unit Js.Promise.t
  ; exit_edit : unit -> unit Js.Promise.t
  ; editing_text : unit -> string option Js.Promise.t
  ; blocks_tree : unit -> block_node list Js.Promise.t
  ; select_blocks : int -> unit Js.Promise.t
  ; copy : unit -> unit Js.Promise.t
  ; paste : unit -> unit Js.Promise.t
  ; undo : unit -> unit Js.Promise.t
  ; redo : unit -> unit Js.Promise.t
  ; search_open : string -> unit Js.Promise.t
  ; search_open_in_right_sidebar : string -> unit Js.Promise.t
  ; wait_for_right_sidebar_block : block_text:string -> unit Js.Promise.t
  ; toggle_right_sidebar : unit -> unit Js.Promise.t
  ; right_sidebar_open : unit -> bool Js.Promise.t
  ; clipboard_write : string -> unit Js.Promise.t
  ; clipboard_write_png : base64:string -> unit Js.Promise.t
  ; wait_for_image_asset : unit -> string Js.Promise.t
    (** Wait for a rendered image asset on the current page and return its block UUID. *)
  ; wait_ms : float -> unit Js.Promise.t
  }

let contents nodes =
  List.map (fun n -> n.content) nodes

let rec equal_node a b =
  a.content = b.content
  && List.length a.children = List.length b.children
  && List.for_all2 equal_node a.children b.children

let equal_tree a b =
  List.length a = List.length b && List.for_all2 equal_node a b

let node content children = { content; children }
let leaf content = { content; children = [] }
