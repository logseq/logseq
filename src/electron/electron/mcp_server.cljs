(ns electron.mcp-server
  "MCP server routes for the desktop API server."
  (:require ["@modelcontextprotocol/sdk/server/mcp.js" :refer [McpServer]]
            ["@modelcontextprotocol/sdk/server/streamableHttp.js" :refer [StreamableHTTPServerTransport]]
            ["@modelcontextprotocol/sdk/types.js" :refer [isInitializeRequest]]
            ["zod/v3" :as z] ;; zod 4 doesn't work w/ mcp - https://github.com/modelcontextprotocol/typescript-sdk/issues/925
            [electron.mcp-transport :as mcp-transport]
            [promesa.core :as p]))

;; Server util fns
;; ===============
;; "Stores transports by session ID"
(defonce ^:private transports
  (atom {}))

(declare create-mcp-api-server)

(defn close-all-sessions!
  "Invalidate IDs synchronously. Each transport retains its original tools."
  []
  (let [open-transports (vals @transports)]
    (reset! transports {})
    (doseq [^js transport open-transports]
      (.close transport))))

(defn- session-not-found [res]
  ;; The spec asks for 404 here so that clients start a new session.
  (-> res
      (.code 404)
      (.send #js {:jsonrpc "2.0"
                  :error #js {:code -32001
                              :message "Session not found"}
                  :id nil})))

;; See https://modelcontextprotocol.io/specification/2025-03-26/basic/transports#streamable-http
;; for how to respond to different MCP requests
(defn handle-post-request [api-fn {:keys [port host mcp-read-only?]} req res]
  (let [session-id (aget (.-headers req) "mcp-session-id")
        existing-transport (and session-id (@transports session-id))]
    (js/console.log "POST /mcp request" session-id (pr-str (.-body req)))
    (cond
      existing-transport
      (mcp-transport/handle-request! existing-transport req res (.-body req))

      session-id
      (session-not-found res)

      (isInitializeRequest (.-body req))
      (let [transport (StreamableHTTPServerTransport.
                       #js {:sessionIdGenerator (comp str random-uuid)
                            :enableDnsRebindingProtection true
                            :allowedHosts #js [(str host ":" port)]})
            mcp-server (create-mcp-api-server api-fn mcp-read-only?)]
        (set! (.-onclose transport)
              (fn []
                (js/console.log "Transport closed" (.-sessionId transport))
                (swap! transports dissoc (.-sessionId transport))))
        (.connect mcp-server transport)
        (mcp-transport/handle-request! transport req res (.-body req))
        (js/console.log "Initialize sessionId" (.-sessionId transport))
        (if (.-sessionId transport)
          (swap! transports assoc (.-sessionId transport) transport)
          (js/console.error "No sessionId to initialize!"))
        res)

      :else
      (do
        (.code res 400)
        (.send res #js {:jsonrpc "2.0"
                        :error #js {:code -32000
                                    :message "Bad Request: No valid session ID provided"}
                        :id nil})))))

(defn handle-get-request
  [req res]
  (let [session-id (aget (.-headers req) "mcp-session-id")
        transport (and session-id (@transports session-id))]
    (js/console.log "GET /mcp" session-id)
    (cond
      transport
      (mcp-transport/handle-request! transport req res)

      session-id
      (session-not-found res)

      :else
      (-> res (.code 400) (.send "Missing session ID")))))

(defn handle-delete-request
  [req res]
  (let [session-id (aget (.-headers req) "mcp-session-id")
        ^js transport (and session-id (@transports session-id))]
    (js/console.log "DELETE /mcp" session-id)
    (cond
      transport
      (do
        (.close transport)
        (-> res (.code 200) (.send #js {:ok true})))

      session-id
      (session-not-found res)

      :else
      (-> res (.code 400) (.send "Missing session ID")))))

(defn mcp-error-response [msg]
  #js {:content
       #js [#js {:type "text"
                 :text msg}]})

(defn mcp-success-response [data]
  (clj->js {:content
            [{:type "text"
              :text (js/JSON.stringify (clj->js data))}]}))

;; API tool fns
;; ============
(defn- unexpected-api-error [error]
  #js {:content
       #js [#js {:type "text"
                 :text (str "Unexpected API error: " (.-message error))}]})

(defn- api-tool
  "Calls API method w/ args and returns a MCP response"
  [api-fn api-method method-args]
  (-> (p/let [body (api-fn api-method method-args)]
        (if-let [error (and body (aget body "error"))]
          (mcp-error-response (str "API Error: " error))
          (mcp-success-response body)))
      (p/catch unexpected-api-error)))

(defn- api-get-page
  [call-api-fn args]
  (call-api-fn "logseq.cli.getPageData" [(aget args "pageName")]))

(defn- api-list-pages
  [call-api-fn args]
  (call-api-fn "logseq.cli.listPages" [#js {:expand (aget args "expand")}]))

(defn- api-list-tags
  [call-api-fn args]
  (call-api-fn "logseq.cli.listTags" [#js {:expand (aget args "expand")}]))

(defn- api-list-properties
  [call-api-fn args]
  (call-api-fn "logseq.cli.listProperties" [#js {:expand (aget args "expand")}]))

(defn- api-search-blocks
  [call-api-fn args]
  (call-api-fn "logseq.app.search" [(aget args "searchTerm") #js {:enable-snippet? false}]))

(defn- api-upsert-nodes
  [call-api-fn args]
  (call-api-fn "logseq.cli.upsertNodes" [(aget args "operations") #js {:dry-run (aget args "dry-run")}]))

(defn- api-insert-block-tree
  [call-api-fn args]
  (call-api-fn "logseq.cli.insertBlockTree"
               [#js {:targetId (aget args "targetId")
                     :position (aget args "position")
                     :blocks (aget args "blocks")}
                #js {:dry-run (aget args "dry-run")}]))

(defn- api-move-blocks
  [call-api-fn args]
  (call-api-fn "logseq.cli.moveBlocks"
               [#js {:blockIds (aget args "blockIds")
                     :targetId (aget args "targetId")
                     :position (aget args "position")}
                #js {:dry-run (aget args "dry-run")}]))

(def ^:private block-node-schema
  (z/lazy
   (fn []
     (z/object
      #js {:title (-> (z/string) (.describe "Block content. [[Page name]] links a page and creates it if missing; [[uuid]] links an existing node. #tags are kept as text."))
           :uuid (-> (z/string) .optional (.describe "Optional new uuid for the block"))
           :children (-> (z/array block-node-schema) .optional (.describe "Child blocks"))}))))

(def ^:private dry-run-schema
  (-> (z/boolean) .optional (.describe "Validate and build the change without writing it")))

(def ^:large-vars/data-var api-tools
  "MCP Tools when calling API server"
  {:listPages
   {:fn api-list-pages
    :config #js {:title "List Pages"
                 :description "List all pages in a graph"
                 :inputSchema
                 #js {:expand (-> (z/boolean) .optional (.describe "Provide additional detail on each page"))}}}
   :getPage
   {:fn api-get-page
    :config #js {:title "Get Page"
                 :description "Get a page's content including its blocks. A property and a tag are pages."
                 :inputSchema #js {:pageName (-> (z/string) (.describe "The page's name or uuid"))}}}
   :upsertNodes
   {:fn api-upsert-nodes
    :write? true
    :config
    #js {:title "Upsert Nodes"
         :description
         "This tool must be called at most once per user request. Never re-call it unless explicitly asked.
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
              * :class-properties - A tag's list of properties, each eing a uuid string or a property's name

         Example inputs with their prompt, description and data as clojure EDN:

         Description: This input adds a new block to page with id '119268a6-704f-4e9e-8c34-36dfc6133729' and update the title of a page with uuid '119268a6-704f-4e9e-8c34-36dfc6133729':

         {:operations
          [{:operation :add
            :entityType :block
            :id nil
            :data {:page-id \"119268a6-704f-4e9e-8c34-36dfc6133729\"
                   :title \"New block text\"}}
           {:operation :edit
            :entity :page
            :id \"119268a6-704f-4e9e-8c34-36dfc6133729\"
            :data {:title \"Revised page title\"}}]}

        Prompt: Add task 't1' to new page 'Inbox'
        Description: This input creates a page 'Inbox' and adds a 't1' block with tag \"00000002-1282-1814-5700-000000000000\" (task) to it:

        {:operations
          [{:operation :add
            :entityType :page
            :id \"temp-Inbox\"
            :data {:title \"Inbox\"}}
           {:operation :add
            :entityType :block
            :data {:page-id \"temp-Inbox\"
                   :title \"t1\"
                   :tags [\"00000002-1282-1814-5700-000000000000\"]}}]}

         Additional advice for building operations:
         * Before creating any page, tag or property, check that it exists with getPage"
         :inputSchema
         #js {:operations
              (z/array
               (z/object
                #js {:operation   (z/enum #js ["add" "edit"])
                     :entityType  (z/enum #js ["block" "page" "tag" "property"])
                     :id          (.optional (z/union #js [(z/string) (z/number) (z/null)]))
                     :data        (-> (z/object #js {}) (.passthrough))}))
              :dry-run (-> (z/boolean) .optional (.describe "Pretend to do batch update. Does everything except actually commit change to db e.g. validation."))}}}
   :insertBlockTree
   {:fn api-insert-block-tree
    :write? true
    :config
    #js {:title "Insert Block Tree"
         :description
         "Inserts blocks, each with optional nested children, at a position relative to a target block or page, in one change.
          Look up uuids with getPage first. Names aren't accepted as ids.
          * position - Where the blocks go relative to targetId:
            * append (default) / prepend - as the last / first children of the target block or page
            * before / after - as siblings right before / after the target block (not valid for a page)
          Returns the created blocks as a tree with their uuids, so later calls can target them."
         :inputSchema
         #js {:targetId (-> (z/string) (.describe "uuid of the target block or page"))
              :position (-> (z/enum #js ["append" "prepend" "before" "after"]) .optional)
              :blocks (z/array block-node-schema)
              :dry-run dry-run-schema}}}
   :moveBlocks
   {:fn api-move-blocks
    :write? true
    :config
    #js {:title "Move Blocks"
         :description
         "Moves existing blocks, together with their children, to a position relative to a target block or page, in one change.
          Look up uuids with getPage first. The moved blocks keep their current order in the outline.
          * position - before / after: siblings right before / after the target block (not valid for a page);
            first-child / last-child: first / last children of the target block or page.
          A block can't be moved into its own children, and pages can't be moved."
         :inputSchema
         #js {:blockIds (-> (z/array (z/string)) (.describe "uuids of the blocks to move"))
              :targetId (-> (z/string) (.describe "uuid of the target block or page"))
              :position (z/enum #js ["before" "after" "first-child" "last-child"])
              :dry-run dry-run-schema}}}
   :searchBlocks
   {:fn api-search-blocks
    :config #js {:title "Search Blocks"
                 :description "Search graph for blocks containing search term"
                 :inputSchema #js {:searchTerm (z/string)}}}
   :listTags
   {:fn api-list-tags
    :config #js {:title "List Tags"
                 :description "List all tags in a graph"
                 :inputSchema
                 #js {:expand (-> (z/boolean) .optional (.describe "Provide additional detail on each tag e.g. their parents (extends) and tag properties"))}}}
   :listProperties
   {:fn api-list-properties
    :config #js {:title "List Properties"
                 :description "List all properties in a graph"
                 :inputSchema
                 #js {:expand (-> (z/boolean) .optional (.describe "Provide additional detail on each property e.g. property type, cardinality"))}}}})

(defn call-api-tool [tool-fn api-fn args]
  (tool-fn (partial api-tool api-fn) args))

;; Server fns
;; ==========
(defn create-mcp-server []
  (McpServer. #js {:name "Logseq MCP Server"
                   :version "0.1.0"}))

(defn create-mcp-api-server
  "Creates a MCP server with the API tools. A read-only server leaves out the
  tools that write to the graph."
  [api-fn read-only?]
  (let [mcp-server (create-mcp-server)]
    (doseq [[k v] api-tools
            :when (not (and read-only? (:write? v)))]
      (.registerTool mcp-server
                     (name k)
                     (:config v)
                     (partial call-api-tool (:fn v) api-fn)))
    mcp-server))
