let jobj fields = Js.Json.JObject fields
let jbool value = Js.Json.JBoolean value

let yojson_field name = function
  | `Assoc fields -> List.assoc_opt name fields
  | _ -> None

let arg args name =
  match yojson_field name args with
  | Some value -> Native_json.js_of_yojson value
  | None -> Js.Json.JNull

let js_nullable_field args name = arg args name

let response_text body =
  let error =
    match Native_json.field "error" body with
    | Some Js.Json.JNull | None -> None
    | Some (Js.Json.JString message) -> Some message
    | Some value -> Some (Native_json.stringify_js value)
  in
  match error with
  | Some message -> Mcp_kit.Tool.error_text ("API Error: " ^ message)
  | None -> Mcp_kit.Tool.text (Native_json.stringify_js body)

let call_api invoke internal values =
  match invoke internal (Array.of_list values) with
  | Ok body -> Ok (response_text body)
  | Error message -> Ok (Mcp_kit.Tool.error_text ("Unexpected API error: " ^ message))

let expand_argument args = jobj [ "expand", arg args "expand" ]

let dry_run_options args =
  match yojson_field "dry-run" args with
  | Some value -> jobj [ "dry-run", Native_json.js_of_yojson value ]
  | None -> jobj []

let api_get_page invoke args =
  call_api invoke "get_page_data" [ arg args "pageName" ]

let api_list_pages invoke args =
  call_api invoke "list_pages" [ expand_argument args ]

let api_list_tags invoke args =
  call_api invoke "list_tags" [ expand_argument args ]

let api_list_properties invoke args =
  call_api invoke "list_properties" [ expand_argument args ]

let api_search_blocks invoke args =
  call_api invoke "search"
    [ arg args "searchTerm"
    ; jobj [ "enable-snippet?", jbool false ]
    ]

let api_upsert_nodes invoke args =
  call_api invoke "upsert_nodes"
    [ arg args "operations"
    ; jobj [ "dry-run", js_nullable_field args "dry-run" ]
    ]

let api_insert_block_tree invoke args =
  call_api invoke "insert_block_tree"
    [ jobj
        [ "targetId", arg args "targetId"
        ; "position", arg args "position"
        ; "blocks", arg args "blocks"
        ]
    ; dry_run_options args
    ]

let api_move_blocks invoke args =
  call_api invoke "move_blocks"
    [ jobj
        [ "blockIds", arg args "blockIds"
        ; "targetId", arg args "targetId"
        ; "position", arg args "position"
        ]
    ; dry_run_options args
    ]

let string_schema description = `Assoc [ "type", `String "string"; "description", `String description ]
let plain_string_schema = `Assoc [ "type", `String "string" ]
let boolean_schema description = `Assoc [ "type", `String "boolean"; "description", `String description ]

let object_schema ?(additional_properties = true) ~properties ~required () =
  `Assoc
    [ "type", `String "object"
    ; "properties", `Assoc properties
    ; "required", `List (List.map (fun name -> `String name) required)
    ; "additionalProperties", `Bool additional_properties
    ]

let upsert_input_schema =
  `Assoc
    [ "type", `String "object"
    ; "properties"
    , `Assoc
        [ ( "operations"
          , `Assoc
              [ "type", `String "array"
              ; "items"
              , `Assoc
                  [ "type", `String "object"
                  ; "properties"
                  , `Assoc
                      [ "operation", `Assoc [ "enum", `List [ `String "add"; `String "edit" ] ]
                      ; "entityType"
                      , `Assoc [ "enum", `List [ `String "block"; `String "page"; `String "tag"; `String "property" ] ]
                      ; "id"
                      , `Assoc
                          [ ( "anyOf"
                            , `List
                                [ `Assoc [ "type", `String "string" ]
                                ; `Assoc [ "type", `String "number" ]
                                ; `Assoc [ "type", `String "null" ]
                                ] )
                          ]
                      ; "data", `Assoc [ "type", `String "object" ]
                      ]
                  ; "required"
                  , `List [ `String "operation"; `String "entityType"; `String "data" ]
                  ; "additionalProperties", `Bool true
                  ]
              ] )
        ; "dry-run"
        , `Assoc
            [ "type", `String "boolean"
            ; "description"
            , `String "Pretend to do batch update. Does everything except actually commit change to db e.g. validation."
            ]
        ]
    ; "required", `List [ `String "operations" ]
    ; "additionalProperties", `Bool true
    ]

let block_tree_input_schema =
  `Assoc
    [ "type", `String "object"
    ; "properties"
    , `Assoc
        [ "targetId", string_schema "uuid of the target block or page"
        ; "position", `Assoc [ "enum", `List [ `String "append"; `String "prepend"; `String "before"; `String "after" ] ]
        ; ( "blocks"
          , `Assoc
              [ "type", `String "array"
              ; "items", `Assoc [ "$ref", `String "#/$defs/blockNode" ]
              ] )
        ; "dry-run", boolean_schema "Validate and build the change without writing it"
        ]
    ; "required", `List [ `String "targetId"; `String "blocks" ]
    ; "additionalProperties", `Bool true
    ; "$defs"
    , `Assoc
        [ ( "blockNode"
          , `Assoc
              [ "type", `String "object"
              ; "properties"
              , `Assoc
                  [ "title"
                  , string_schema
                      "Block content. [[Page name]] links a page and creates it if missing; [[uuid]] links an existing node. #tags are kept as text."
                  ; "uuid", `Assoc [ "type", `String "string"; "description", `String "Optional new uuid for the block" ]
                  ; "children", `Assoc [ "type", `String "array"; "items", `Assoc [ "$ref", `String "#/$defs/blockNode" ] ]
                  ]
              ; "required", `List [ `String "title" ]
              ; "additionalProperties", `Bool true
              ] )
        ]
    ]

let move_blocks_input_schema =
  object_schema
    ~properties:
      [ "blockIds"
      , `Assoc
          [ "type", `String "array"
          ; "items", plain_string_schema
          ; "description", `String "uuids of the blocks to move"
          ]
      ; "targetId", string_schema "uuid of the target block or page"
      ; "position", `Assoc [ "enum", `List [ `String "before"; `String "after"; `String "first-child"; `String "last-child" ] ]
      ; "dry-run", boolean_schema "Validate and build the change without writing it"
      ]
    ~required:[ "blockIds"; "targetId"; "position" ]
    ()

let expand_input_schema detail =
  object_schema
    ~properties:[ "expand", boolean_schema detail ]
    ~required:[] ()

let make_tool invoke ~title ~description ~input_schema name api_fn =
  Mcp_kit.Tool.make ~title ~description ~input_schema name (fun args ->
      api_fn invoke args)

let tools invoke =
  [ make_tool invoke ~title:"List Pages" ~description:"List all pages in a graph"
      ~input_schema:(expand_input_schema "Provide additional detail on each page")
      "listPages" api_list_pages
  ; make_tool invoke ~title:"Get Page"
      ~description:"Get a page's content including its blocks. A property and a tag are pages."
      ~input_schema:(object_schema ~properties:[ "pageName", string_schema "The page's name or uuid" ] ~required:[ "pageName" ] ())
      "getPage" api_get_page
  ; make_tool invoke ~title:"Upsert Nodes"
      ~description:
        {|This tool must be called at most once per user request. Never re-call it unless explicitly asked.
It takes an object with field :operations, which is an array of operation objects.
Each operation creates or edits a page, block, tag or property. Each operation is a object
that must have :operation, :entityType and :data fields. More about fields in an operation object:
  * :operation  - Either :add or :edit
  * :entityType - What type of node, e.g. :block, :page, :tag or :property
  * :id - For :edit, this _must_ be a string uuid. For :add, use a temporary unique string if the new page is referenced by later operations e.g. add blocks
  * :data - A map of fields to set or update. This map can have the following keys:
    * :title - A page/tag/property's name or a block's content
    * :page-id - A page string uuid of a block. Required when adding a block.
    * :tags - A list of tags as string uuids
    * :property-type - A property's type
    * :property-cardinality - A property's cardinality. Must be :one or :many
    * :property-classes - A property's list of allowed tags, each being a uuid string or a tag's name
    * :class-extends - List of parent tags, each being a uuid string or a tag's name
    * :class-properties - A tag's list of properties, each being a uuid string or a property's name

Example inputs with their prompt, description and data as clojure EDN:

Description: This input adds a new block to page with id '119268a6-704f-4e9e-8c34-36dfc6133729' and update the title of a page with uuid '119268a6-704f-4e9e-8c34-36dfc6133729':

{:operations
 [{:operation :add
   :entityType :block
   :id nil
   :data {:page-id "119268a6-704f-4e9e-8c34-36dfc6133729"
          :title "New block text"}}
  {:operation :edit
   :entity :page
   :id "119268a6-704f-4e9e-8c34-36dfc6133729"
   :data {:title "Revised page title"}}]}

Prompt: Add task 't1' to new page 'Inbox'
Description: This input creates a page 'Inbox' and adds a 't1' block with tag "00000002-1282-1814-5700-000000000000" (task) to it:

{:operations
 [{:operation :add
   :entityType :page
   :id "temp-Inbox"
   :data {:title "Inbox"}}
  {:operation :add
   :entityType :block
   :data {:page-id "temp-Inbox"
          :title "t1"
          :tags ["00000002-1282-1814-5700-000000000000"]}}]}

Additional advice for building operations:
* Before creating any page, tag or property, check that it exists with getPage|}
      ~input_schema:upsert_input_schema "upsertNodes" api_upsert_nodes
  ; make_tool invoke ~title:"Insert Block Tree"
      ~description:
        {|Inserts blocks, each with optional nested children, at a position relative to a target block or page, in one change.
Look up uuids with getPage first. Names aren't accepted as ids.
* position - Where the blocks go relative to targetId:
* append (default) / prepend - as the last / first children of the target block or page
* before / after - as siblings right before / after the target block (not valid for a page)
Returns the created blocks as a tree with their uuids, so later calls can target them.|}
      ~input_schema:block_tree_input_schema "insertBlockTree" api_insert_block_tree
  ; make_tool invoke ~title:"Move Blocks"
      ~description:
        {|Moves existing blocks, together with their children, to a position relative to a target block or page, in one change.
Look up uuids with getPage first. The moved blocks keep their current order in the outline.
* position - before / after: siblings right before / after the target block (not valid for a page);
first-child / last-child: first / last children of the target block or page.
A block can't be moved into its own children, and pages can't be moved.|}
      ~input_schema:move_blocks_input_schema "moveBlocks" api_move_blocks
  ; make_tool invoke ~title:"Search Blocks" ~description:"Search graph for blocks containing search term"
      ~input_schema:(object_schema ~properties:[ "searchTerm", plain_string_schema ] ~required:[ "searchTerm" ] ())
      "searchBlocks" api_search_blocks
  ; make_tool invoke ~title:"List Tags" ~description:"List all tags in a graph"
      ~input_schema:(expand_input_schema "Provide additional detail on each tag e.g. their parents (extends) and tag properties")
      "listTags" api_list_tags
  ; make_tool invoke ~title:"List Properties" ~description:"List all properties in a graph"
      ~input_schema:(expand_input_schema "Provide additional detail on each property e.g. property type, cardinality")
      "listProperties" api_list_properties
  ]

let create_server invoke =
  let server = Mcp_kit.Server.create ~name:"Logseq MCP Server" ~version:"0.1.0" () in
  match Mcp_kit.Server.add_tools server (tools invoke) with
  | Ok server -> server
  | Error error ->
      invalid_arg
        (match error with
         | Mcp_kit.Server.Duplicate_tool name -> "duplicate MCP tool: " ^ name
         | Mcp_kit.Server.Duplicate_resource name -> "duplicate MCP resource: " ^ name
         | Mcp_kit.Server.Duplicate_resource_template name ->
             "duplicate MCP resource template: " ^ name
         | Mcp_kit.Server.Duplicate_prompt name -> "duplicate MCP prompt: " ^ name)

let tool_names () =
  [ "listPages"; "getPage"; "upsertNodes"; "insertBlockTree"; "moveBlocks"
  ; "searchBlocks"; "listTags"; "listProperties" ]
