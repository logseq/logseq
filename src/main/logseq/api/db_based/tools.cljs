(ns logseq.api.db-based.tools
  "Shared helpers for db-based API calls."
  (:require [clojure.string :as string]
            [datascript.core :as d]
            [logseq.api.db-based.util :as api-util]
            [logseq.common.util :as common-util]
            [logseq.common.util.date-time :as date-time-util]
            [logseq.common.util.namespace :as ns-util]
            [logseq.common.util.page-ref :as page-ref]
            [logseq.db :as ldb]
            [logseq.db.frontend.class :as db-class]
            [logseq.db.frontend.content :as db-content]
            [logseq.db.frontend.entity-util :as entity-util]
            [logseq.db.frontend.property :as db-property]
            [logseq.db.frontend.property.type :as db-property-type]
            [logseq.outliner.core :as outliner-core]
            [logseq.outliner.page :as outliner-page]
            [logseq.outliner.tree :as otree]
            [logseq.outliner.validate :as outliner-validate]
            [malli.core :as m]
            [malli.error :as me]))

(defn list-properties
  "Main fn for ListProperties tool"
  [db {:keys [expand]}]
  (->> (d/datoms db :avet :block/tags :logseq.class/Property)
       (map #(d/entity db (:e %)))
       #_((fn [x] (prn :prop-keys (distinct (mapcat keys x))) x))
       (map (fn [e]
              (if expand
                (cond-> (into {} e)
                  true
                  (dissoc :block/tags :block/order :block/refs :block/name :db/index
                          :logseq.property/default-value)
                  true
                  (update :block/uuid str)
                  (:logseq.property/classes e)
                  (update :logseq.property/classes #(mapv :db/ident %))
                  (:logseq.property/description e)
                  (update :logseq.property/description db-property/property-value-content))
                {:block/title (:block/title e)
                 :block/uuid (str (:block/uuid e))})))))

(defn list-tags
  "Main fn for ListTags tool"
  [db {:keys [expand]}]
  (->> (d/datoms db :avet :block/tags :logseq.class/Tag)
       (map #(d/entity db (:e %)))
       (map (fn [e]
              (if expand
                (cond-> (into {} e)
                  true
                  (dissoc :block/tags :block/order :block/refs :block/name)
                  true
                  (update :block/uuid str)
                  (:logseq.property.class/extends e)
                  (update :logseq.property.class/extends #(mapv :db/ident %))
                  (:logseq.property.class/properties e)
                  (update :logseq.property.class/properties #(mapv :db/ident %))
                  (:logseq.property.view/type e)
                  (assoc :logseq.property.view/type (:db/ident (:logseq.property.view/type e)))
                  (:logseq.property/description e)
                  (update :logseq.property/description db-property/property-value-content))
                {:block/title (:block/title e)
                 :block/uuid (str (:block/uuid e))})))))

(defn- get-page-blocks
  [db page-id]
  (let [datoms (d/datoms db :avet :block/page page-id)
        block-eids (mapv :e datoms)
        block-ents (map #(d/entity db %) block-eids)
        blocks (map #(assoc % :block/title (db-content/recur-replace-uuid-in-block-title %)) block-ents)]
    (otree/blocks->vec-tree db blocks page-id)))

(def remove-hidden-properties api-util/remove-hidden-properties)

(defn- sanitize-page-block
  "Apply API cleanup to a page-tree node and every descendant.
  Keep :block/children so GetPage / get-page-data can return the full outline."
  [block]
  (let [children (:block/children block)]
    (cond-> (-> block
                remove-hidden-properties
                ;; :block/page is an untranslated entity; empty children are omitted
                ;; so leaf blocks keep the previous top-level field set
                (dissoc :block/page :block/children)
                (update :block/uuid str))
      (seq children)
      (assoc :block/children (mapv sanitize-page-block children)))))

(defn get-page-data
  "Get page data for GetPage tool including the page's entity and its blocks
  as a nested tree under :block/children."
  [db page-name-or-uuid]
  (when-let [page (ldb/get-page db page-name-or-uuid)]
    {:entity (-> (remove-hidden-properties page)
                 (dissoc :block/tags :block/refs)
                 (update :block/uuid str))
     :blocks (mapv sanitize-page-block (get-page-blocks db (:db/id page)))}))

(defn list-pages
  "Main fn for ListPages tool"
  [db {:keys [expand]}]
  (->> (d/datoms db :avet :block/name)
       (map #(d/entity db (:e %)))
       (remove entity-util/hidden?)
       (map (fn [e]
              (if expand
                (-> e
                    ;; Until there are options to limit pages, return minimal info to avoid
                    ;; exceeding max payload size
                    (select-keys [:block/uuid :block/title :block/created-at :block/updated-at])
                    (update :block/uuid str))
                {:block/title (:block/title e)
                 :block/uuid (str (:block/uuid e))})))))

;; upsert-nodes tool
;; =================
(defn- get-ident [idents title]
  (or (get idents title)
      (throw (ex-info (str "No ident found for " (pr-str title)) {}))))

(defn- build-add-block [op {:keys [class-idents]}]
  (cond-> {:block/title (get-in op [:data :title])}
    (get-in op [:data :tags])
    (assoc :build/tags (mapv #(get-ident class-idents %) (get-in op [:data :tags])))))

(defn- ops->new-page-ids
  "Local :id's of pages added in the same call"
  [operations]
  (->> operations
       (filter #(and (= "page" (:entityType %)) (= "add" (:operation %))))
       (keep :id)
       set))

(defn- ops->existing-pages-and-blocks
  "Converts block operations for existing pages and prepares them for :pages-and-blocks"
  [db operations idents]
  (let [new-page-ids (ops->new-page-ids operations)
        new-blocks-for-existing-pages
        (->> (filter #(and (= "block" (:entityType %))
                           (= "add" (:operation %))
                           (not (contains? new-page-ids (get-in % [:data :page-id])))) operations)
             (map (fn [op] (assoc op ::page-id (uuid (get-in op [:data :page-id]))))))
        edit-blocks
        (->> (filter #(and (= "block" (:entityType %)) (= "edit" (:operation %))) operations)
             (map (fn [op]
                    (let [block-uuid (uuid (:id op))
                          ent (d/entity db [:block/uuid block-uuid])]
                      (when-not (:block/page ent)
                        (throw (ex-info "Block edit operation requires a block to have a page." {})))
                      (assoc op ::page-id (get-in ent [:block/page :block/uuid]))))))]
    (->> (concat new-blocks-for-existing-pages edit-blocks)
         (group-by ::page-id)
         (map (fn [[page-id ops]]
                {:page {:block/uuid page-id}
                 :blocks (mapv (fn [op]
                                 (if (= "add" (:operation op))
                                   (build-add-block op idents)
                                   ;; edit :block
                                   (cond-> {:block/uuid (uuid (:id op))}
                                     (get-in op [:data :title])
                                     (assoc :block/title (get-in op [:data :title])))))
                               ops)})))))

(defn- ops->pages-and-blocks
  [db operations idents]
  (let [new-blocks-by-page
        (group-by #(get-in % [:data :page-id])
                  (filter #(and (= "block" (:entityType %)) (= "add" (:operation %))) operations))
        new-pages (filter #(and (= "page" (:entityType %)) (= "add" (:operation %))) operations)
        pages-and-blocks
        (into (mapv (fn [op]
                      (cond-> {:page (if-let [journal-day (date-time-util/journal-title->int
                                                           (get-in op [:data :title])
                                                           ;; consider user's date-formatter as needed
                                                           (date-time-util/safe-journal-title-formatters nil))]
                                       {:build/journal journal-day}
                                       {:block/title (get-in op [:data :title])})}
                        (some->> (:id op) (get new-blocks-by-page))
                        (assoc :blocks
                               (mapv #(build-add-block % idents) (get new-blocks-by-page (:id op))))))
                    new-pages)
              (ops->existing-pages-and-blocks db operations idents))]
    pages-and-blocks))

(defn- ops->classes
  [operations {:keys [property-idents class-idents existing-classes]}]
  (let [new-classes (filter #(and (= "tag" (:entityType %)) (= "add" (:operation %))) operations)
        classes (merge
                 (into {} (keep (fn [[k v]]
                                  ;; Removing existing until edits are supported
                                  (when-not (existing-classes v) [v {:block/title k}]))
                                class-idents))
                 (->> new-classes
                      (map (fn [{:keys [data] :as op}]
                             (let [title (get-in op [:data :title])
                                   class-m (cond-> {:block/title title}
                                             (:class-extends data)
                                             (assoc :build/class-extends (mapv #(get-ident class-idents %) (:class-extends data)))
                                             (:class-properties data)
                                             (assoc :build/class-properties (mapv #(get-ident property-idents %) (:class-properties data))))]
                               [(get-ident class-idents title) class-m])))
                      (into {})))]
    classes))

(defn- ops->properties
  [operations {:keys [property-idents class-idents existing-properties]}]
  (let [new-properties (filter #(and (= "property" (:entityType %)) (= "add" (:operation %))) operations)
        properties
        (merge
         existing-properties
         (->> new-properties
              (map (fn [{:keys [data] :as op}]
                     (let [title (get-in op [:data :title])
                           prop-m (cond-> {:block/title title}
                                    (some->> (:property-type data) keyword (contains? (set db-property-type/user-built-in-property-types)))
                                    (assoc :logseq.property/type (keyword (:property-type data)))
                                    (= "many" (:property-cardinality data))
                                    (assoc :db/cardinality :db.cardinality/many)
                                    (:property-classes data)
                                    (assoc :build/property-classes
                                           (mapv #(get-ident class-idents %) (:property-classes data))
                                           :logseq.property/type :node))]
                       [(get-ident property-idents title) prop-m])))
              (into {})))]
    properties))

(defn- operations->idents
  "Creates property and class idents from all uses of them in operations"
  [db operations]
  (let [existing-classes (atom #{})
        existing-properties (atom {})
        property-idents
        (->> (filter #(and (= "property" (:entityType %)) (= "add" (:operation %)))
                     operations)
             (map #(get-in % [:data :title]))
             (into (mapcat #(get-in % [:data :class-properties])
                           (filter #(and (= "tag" (:entityType %)) (= "add" (:operation %)))
                                   operations)))
             distinct
             (map #(vector % (if (common-util/uuid-string? %)
                               (let [ent (d/entity db [:block/uuid (uuid %)])
                                     ident (:db/ident ent)]
                                 (when-not (entity-util/property? ent)
                                   (throw (ex-info (str (pr-str (:block/title ent))
                                                        " is not a property and can't be used as one")
                                                   {})))
                                 (swap! existing-properties assoc ident (select-keys ent [:db/cardinality :logseq.property/type]))
                                 ident)
                               (db-property/create-user-property-ident-from-name %))))
             (into {}))
        class-idents
        (->> (filter #(and (= "tag" (:entityType %)) (= "add" (:operation %))) operations)
             (mapcat (fn [op]
                       (into [(get-in op [:data :title])] (get-in op [:data :class-extends]))))
             (into (mapcat #(get-in % [:data :property-classes])
                           (filter #(and (= "property" (:entityType %)) (= "add" (:operation %)))
                                   operations)))
             (into (mapcat #(get-in % [:data :tags])
                           (filter #(and (= "block" (:entityType %)) (= "add" (:operation %)))
                                   operations)))
             distinct
             (map #(vector % (if (common-util/uuid-string? %)
                               (let [ent (d/entity db [:block/uuid (uuid %)])
                                     ident (:db/ident ent)]
                                 (when-not (entity-util/class? ent)
                                   (throw (ex-info (str (pr-str (:block/title ent))
                                                        " is not a tag and can't be used as one")
                                                   {})))
                                 (swap! existing-classes conj ident)
                                 ident)
                               (db-class/create-user-class-ident-from-name db %))))
             (into {}))]
    {:property-idents property-idents
     :class-idents class-idents
     :existing-classes @existing-classes
     :existing-properties @existing-properties}))

(def ^:private add-non-block-schema
  [:map
   [:data [:map
           [:title :string]]]])

(def ^:private uuid-string
  [:and :string [:fn {:error/message "Must be a uuid string"} common-util/uuid-string?]])

(def ^:private upsert-nodes-operation-schema
  [:and
   ;; Base schema. Has some overlap with inputSchema
   [:map
    {:closed true}
    [:operation [:enum "add" "edit"]]
    [:entityType [:enum "block" "page" "tag" "property"]]
    [:id {:optional true} [:or :string :nil]]
    [:data [:map
            [:title {:optional true} :string]
            [:page-id {:optional true} :string]
            [:tags {:optional true} [:sequential uuid-string]]
            [:property-type {:optional true} :string]
            [:property-cardinality {:optional true} [:enum "many" "one"]]
            [:property-classes {:optional true} [:sequential :string]]
            [:class-extends {:optional true} [:sequential :string]]
            [:class-properties {:optional true} [:sequential :string]]]]]
   ;; Validate special cases of operation and entityType e.g. required keys and uuid strings
   [:multi {:dispatch (juxt :operation :entityType)}
    [["add" "block"] [:map
                      [:data [:map {:closed true}
                              [:tags {:optional true} [:sequential uuid-string]]
                              [:title :string]
                              [:page-id :string]]]]]
    [["add" "page"] add-non-block-schema]
    [["add" "tag"] add-non-block-schema]
    [["add" "property"] add-non-block-schema]
    [["edit" "block"] [:map
                       [:id uuid-string]
                       ;; :tags not supported yet
                       [:data [:map {:closed true}
                               [:title :string]]]]]
    ;; other edit's
    [::m/default [:map [:id uuid-string]]]]])

(def ^:private Upsert-nodes-operations-schema
  [:sequential upsert-nodes-operation-schema])

(defn- assert-add-block-page-ids!
  "page-id must be the :id of a page added in the same call or the uuid of an
   existing page. A page name is not resolved and would otherwise be silently dropped."
  [db operations]
  (let [new-page-ids (ops->new-page-ids operations)]
    (doseq [op (filter #(and (= "block" (:entityType %)) (= "add" (:operation %))) operations)]
      (let [page-id (get-in op [:data :page-id])]
        (when-not (contains? new-page-ids page-id)
          (when-not (common-util/uuid-string? page-id)
            (throw (ex-info (str "Block page-id " (pr-str page-id)
                                 " must be a page uuid or the id of a page added in the same call")
                            {:page-id page-id})))
          (when-not (entity-util/page? (d/entity db [:block/uuid (uuid page-id)]))
            (throw (ex-info (str "Block page-id " (pr-str page-id) " is not an existing page")
                            {:page-id page-id}))))))))

(defn- validate-import-edn
  "Validates everything as coming from add operations, failing fast on first invalid
  node. Will need to adjust add operation assumption when supporting editing pages"
  [{:keys [pages-and-blocks properties classes]}]
  (try
    (doseq [{:block/keys [title] :as m}
            ;; Only validate new properties
            (filter :block/title (vals properties))]
      (outliner-validate/validate-property-title title {:entity-type :property :title title :entity-map m})
      (outliner-validate/validate-page-title-characters title {:entity-type :property :title title :entity-map m})
      (outliner-validate/validate-page-title title {:entity-type :property :title title :entity-map m}))
    (doseq [{:block/keys [title] :as m} (vals classes)]
      (outliner-validate/validate-page-title-characters title {:entity-type :tag :title title :entity-map m})
      (outliner-validate/validate-page-title title {:entity-type :tag :title title :entity-map m}))
    (doseq [{:block/keys [title] :as m} (map :page pages-and-blocks)]
      ;; title is only present for new pages
      (when title
        (outliner-validate/validate-page-title-characters title {:entity-type :page :title title :entity-map m})
        (outliner-validate/validate-page-title title {:entity-type :page :title title :entity-map m})))
    (catch :default e
      (js/console.error e)
      (throw (ex-info (str (string/capitalize (name (get (ex-data e) :entity-type :page)))
                           " " (pr-str (:title (ex-data e))) " is invalid: " (ex-message e))
                      (ex-data e))))))

(defn ^:api build-upsert-nodes-edn
  "Given llm generated operations, builds the import EDN, validates it and returns it. It fails
   fast on anything invalid"
  [db operations*]
  ;; Only support these operations with appropriate outliner validations
  (when (seq (filter #(and (#{"page" "tag" "property"} (:entityType %)) (= "edit" (:operation %))) operations*))
    (throw (ex-info "Editing a page, tag or property isn't supported yet" {})))
  (let [operations
        (->> operations*
             ;; normalize classes as they sometimes have titles in :name
             (map #(if (and (= "tag" (:entityType %)) (= "add" (:operation %)))
                     (assoc-in % [:data :title]
                               (or (get-in % [:data :name]) (get-in % [:data :title])))
                     %)))
        ;; _ (prn :ops operations)
        _ (when-let [errors (m/explain Upsert-nodes-operations-schema operations)]
            (throw (ex-info (str "Tool arguments are invalid:\n" (me/humanize errors))
                            {:errors errors})))
        _ (assert-add-block-page-ids! db operations)
        idents (operations->idents db operations)
        pages-and-blocks (ops->pages-and-blocks db operations idents)
        classes (ops->classes operations idents)
        properties (ops->properties operations idents)
        import-edn
        (cond-> {}
          (seq pages-and-blocks)
          (assoc :pages-and-blocks pages-and-blocks)
          (seq classes)
          (assoc :classes classes)
          (seq properties)
          (assoc :properties properties))]
    (validate-import-edn import-edn)
    import-edn))


;; insertBlockTree and moveBlocks tools
;; ====================================
(def ^:private insert-positions
  "insertBlockTree positions to resolve-position ones. append and prepend are
  the semantic API's names for adding children."
  {"append" "last-child"
   "prepend" "first-child"
   "before" "before"
   "after" "after"})

(def ^:private move-positions #{"before" "after" "first-child" "last-child"})

(defn- invalid-input!
  [message]
  (throw (ex-info message {})))

(defn- live-node!
  "Returns the live (not recycled) node with uuid string `id`. `label` names
  the argument in errors."
  [db label id]
  (when-not (and (string? id) (common-util/uuid-string? id))
    (invalid-input! (str label " " (pr-str id) " must be a uuid string")))
  (let [entity (d/entity db [:block/uuid (uuid id)])]
    (when (or (nil? entity) (ldb/recycled? entity))
      (invalid-input! (str label " " (pr-str id) " doesn't exist")))
    entity))

(defn- validate-block-tree!
  "Checks titles and optional uuids of `nodes`, which must be new and unique."
  [db nodes]
  (let [*seen (volatile! #{})]
    (letfn [(check! [nodes]
              (when-not (and (sequential? nodes) (seq nodes))
                (invalid-input! "blocks and children must be non-empty arrays"))
              (doseq [{:keys [title children] :as node} nodes]
                (when-not (and (string? title) (not (string/blank? title)))
                  (invalid-input! "Every block needs a non-blank title"))
                (when (contains? node :uuid)
                  (let [id (:uuid node)]
                    (when-not (and (string? id) (common-util/uuid-string? id))
                      (invalid-input! (str "Block uuid " (pr-str id) " must be a uuid string")))
                    (when (or (contains? @*seen (uuid id))
                              (d/entity db [:block/uuid (uuid id)]))
                      (invalid-input! (str "Block uuid " id " is already used")))
                    (vswap! *seen conj (uuid id))))
                (when (contains? node :children)
                  (check! children))))]
      (check! nodes))))

(defn- assign-uuids
  [nodes]
  (mapv (fn [{:keys [children] :as node}]
          (cond-> (assoc node :uuid (if-let [id (:uuid node)] (uuid id) (random-uuid)))
            (seq children) (update :children assign-uuids)))
        nodes))

(def ^:private code-or-ref-re
  "Matches code and `[[ref]]`s from left to right, with the code rules of mldoc.
  Only a ref has groups: an optional `#` and its inner text."
  (->> [;; an escaped backslash, backtick or bracket
        #"\\[\\`\[]"
        ;; a fenced block
        #"^[ \t]*(?:```|~~~).*\n(?:[\s\S]*?\n)??[ \t]*(?:```|~~~)"
        ;; a fenced block in a quote
        #"^[ \t]*>[ \t>]*(?:```|~~~).*\n(?:[\s\S]*?\n)??[ \t>]*(?:```|~~~)"
        ;; a run of four backticks, which is plain text
        #"````"
        ;; an inline code span, on one line
        #"(?!.*\|[ \t]*$)(?:``(?:(?!``).)+``|`[^`\n]+`)"
        ;; an inline code span in a table row. Cells are parsed separately, so it can't
        ;; contain `|`. A line that ends with `|` is taken as a row.
        #"``(?:(?!``)[^|\n])+``|`[^`|\n]+`"
        ;; a ref
        #"(#?)\[\[(.*?)\]\]"]
       (map #(.-source ^js %))
       (string/join "|")
       (str "(?m)")
       re-pattern))

(defn- existing-namespace-page
  "The page that namespaced `title` such as `Projects/Alpha` names: the
  `Alpha` child of page `Projects`."
  [db title]
  (let [[root & parts] (->> (string/split title ns-util/parent-re)
                            (map string/trim)
                            (remove string/blank?))]
    (reduce (fn [parent part]
              (let [page-name (common-util/page-name-sanity-lc part)]
                (or (some #(when (= page-name (:block/name %)) %) (:block/_parent parent))
                    (reduced nil))))
            (ldb/get-page db root)
            parts)))

(defn- ensure-page!
  "Returns the uuid of the page `title` names. A missing or recycled page is
  created in `preview`, with the checks of the real create, and added to
  `*new-pages`."
  [preview *new-pages title namespaced?]
  (let [db @preview
        page (if namespaced? (existing-namespace-page db title) (ldb/get-page db title))]
    (if (and page (not (ldb/recycled? page)))
      (:block/uuid page)
      (let [[_ page-uuid] (try
                            (outliner-page/create! preview title {:uuid (random-uuid)
                                                                  :split-namespace? true})
                            (catch :default e
                              (invalid-input! (str "[[" title "]] can't be created: " (ex-message e)))))]
        (when (and namespaced?
                   (not= page-uuid (:block/uuid (existing-namespace-page @preview title))))
          (invalid-input! (str "[[" title "]] resolved outside the requested namespace")))
        (when-not (identical? db @preview)
          (vswap! *new-pages conj {:title title :uuid page-uuid}))
        page-uuid))))

(defn- ensure-namespace-page!
  "Like `ensure-page!` for a namespaced `title`. Ensures `Area`, `Area/Sub` and
  `Area/Sub/Leaf` one by one, because creating only the leaf gives its missing
  parents uuids that other refs can't know."
  [preview *new-pages title]
  (let [parts (->> (string/split title ns-util/parent-re)
                   (map string/trim)
                   (remove string/blank?))]
    (when (empty? parts)
      (invalid-input! (str "[[" title "]] isn't a page name")))
    (last (mapv #(ensure-page! preview *new-pages % true)
                (reductions #(str %1 ns-util/parent-char %2) parts)))))

(defn- resolve-title-ref
  "Returns the uuid of the node that the inner text of a `[[ref]]` refers to,
  like the editor does: a uuid must be an existing node, a name links an
  existing page, or a page created before the insert."
  [preview *new-pages raw-value]
  (let [value (string/trim raw-value)]
    (if (common-util/uuid-string? value)
      (let [entity (d/entity @preview [:block/uuid (uuid value)])]
        (when (or (nil? entity) (ldb/recycled? entity))
          (invalid-input! (str "[[" value "]] doesn't refer to an existing node")))
        (:block/uuid entity))
      (let [journal-day (date-time-util/journal-title->int
                         value
                         (date-time-util/safe-journal-title-formatters
                          (:logseq.property.journal/title-format (d/entity @preview :logseq.class/Journal))))]
        (if (and (nil? journal-day) (ns-util/namespace-page? value))
          (ensure-namespace-page! preview *new-pages value)
          (ensure-page! preview *new-pages value false))))))

(defn- node->block
  "Replaces the `[[ref]]`s in the title of a node with id refs. Code and
  `#[[tag]]`s stay text."
  [preview *new-pages {node-uuid :uuid title :title}]
  (let [*refs (volatile! [])
        title' (string/replace
                title code-or-ref-re
                (fn [[matched hash-prefix value]]
                  (if (or (= "#" hash-prefix) (string/blank? value))
                    matched
                    (let [ref-uuid (resolve-title-ref preview *new-pages value)]
                      (vswap! *refs conj [:block/uuid ref-uuid])
                      (page-ref/->page-ref ref-uuid)))))
        refs (into [] (distinct) @*refs)]
    (cond-> {:block/uuid node-uuid
             :block/title title'
             :block/level 1}
      (seq refs) (assoc :block/refs refs))))

(def ^:private insert-opts
  "Options of every insert. :outliner-real-op :insert-block-tree makes
  insert-blocks check at write time that the new uuids are still unused."
  {:keep-uuid? true
   :replace-empty-target? false
   :outliner-real-op :insert-block-tree})

(defn- insert-ops
  "One insert per list of siblings: `nodes` at [target-id opts], then the children
  of each node appended under it."
  [preview *new-pages nodes target-id opts]
  (into [{:blocks (mapv #(node->block preview *new-pages %) nodes)
          :target-id target-id
          :opts opts}]
        (mapcat (fn [{node-uuid :uuid children :children}]
                  (when (seq children)
                    (insert-ops preview *new-pages children node-uuid
                                (assoc insert-opts :sibling? false :bottom? true)))))
        nodes))

(defn- ->result-tree
  [nodes]
  (mapv (fn [{node-uuid :uuid title :title children :children}]
          (cond-> {:uuid (str node-uuid) :title title}
            (seq children) (assoc :children (->result-tree children))))
        nodes))

(defn ^:api build-insert-block-tree
  "Builds the inserts for the insertBlockTree tool from `args`
  {:targetId :position :blocks}. Fails fast on invalid input. Returns
  {:pages [{:title :uuid}] :inserts [{:blocks :target-id :opts}] :blocks result-tree}:
  the pages that refs need are created first, then each insert is applied with
  insert-blocks in order, in one transaction."
  [db {:keys [targetId position blocks]}]
  (let [target (live-node! db "targetId" targetId)
        position' (get insert-positions (or position "append"))
        _ (when-not position'
            (invalid-input! (str "position " (pr-str position) " must be one of append, prepend, before or after")))
        _ (validate-block-tree! db blocks)
        [target' opts] (or (outliner-core/resolve-position db target position')
                           (invalid-input! (str "position " position " can't be used with a page or property value target")))
        _ (when-not (outliner-core/insert-allowed? db target' opts)
            (invalid-input! "Blocks can't be inserted here: the target is a property value that can't have children"))
        nodes (assign-uuids blocks)
        *new-pages (volatile! [])
        ;; Isolated copy where the pages that refs need are created
        preview (ldb/temp-conn-from-db db)]
    (try
      (let [inserts (insert-ops preview *new-pages nodes (:block/uuid target)
                                (assoc insert-opts :relative-position position'))]
        {:pages @*new-pages
         :inserts inserts
         :blocks (->result-tree nodes)})
      (finally
        (reset! preview nil)))))

(defn ^:api build-move-blocks
  "Builds the move for the moveBlocks tool from `args` {:blockIds :targetId
  :position}. Fails fast on invalid input. Returns {:block-ids :target-id :opts}."
  [db {:keys [blockIds targetId position]}]
  (when-not (and (sequential? blockIds) (seq blockIds))
    (invalid-input! "blockIds must be a non-empty array"))
  (when-not (= (count blockIds) (count (distinct blockIds)))
    (invalid-input! "blockIds must not repeat a block"))
  (when-not (contains? move-positions position)
    (invalid-input! (str "position " (pr-str position) " must be one of before, after, first-child or last-child")))
  (let [blocks (mapv #(live-node! db "blockIds item" %) blockIds)
        target (live-node! db "targetId" targetId)
        moving-ids (set (map :db/id blocks))]
    (when-let [page (some #(when (entity-util/page? %) %) blocks)]
      (invalid-input! (str "Page " (pr-str (:block/title page)) " can't be moved")))
    (when (some outliner-validate/built-in-entity? blocks)
      (invalid-input! "Built-in nodes can't be moved"))
    (when (contains? moving-ids (:db/id target))
      (invalid-input! "targetId can't be one of blockIds"))
    (when (some #(contains? moving-ids (:db/id %))
                (ldb/get-block-parents db (:block/uuid target) {}))
      (invalid-input! "A block can't be moved into its own children"))
    (let [[target' opts] (or (outliner-core/resolve-position db target position moving-ids)
                             (invalid-input! (str "position " position " can't be used with a page or property value target")))]
      (when-not (outliner-core/move-allowed? db blocks target' opts)
        (invalid-input! "Blocks can't be moved here: check comments, property targets and nonconsecutive property selections"))
      {:block-ids (mapv :block/uuid blocks)
       :target-id (:block/uuid target)
       :opts {:relative-position position}})))
