(ns logseq.api.db-based
  "DB version related fns"
  (:require ["@emoji-mart/data" :as emoji-data]
            [cljs-bean.core :as bean]
            [cljs.reader]
            [clojure.string :as string]
            [frontend.db.async :as db-async]
            [frontend.handler.common.page :as page-common-handler]
            [frontend.handler.db-based.page :as db-page-handler]
            [frontend.handler.db-based.property :as db-property-handler]
            [frontend.handler.editor :as editor-handler]
            [frontend.handler.page :as page-handler]
            [frontend.modules.layout.core]
            [frontend.state :as state]
            [frontend.util :as util]
            [frontend.util.entity :as entity]
            [goog.object :as gobj]
            [logseq.api.block :as api-block]
            [logseq.common.util :as common-util]
            [logseq.db :as ldb]
            [logseq.graph-parser.text :as text]
            [logseq.outliner.core :as outliner-core]
            [logseq.sdk.core]
            [logseq.sdk.experiments]
            [logseq.sdk.utils :as sdk-utils]
            [promesa.core :as p]))

(defonce ^:private name->emoji
  (->> (vals (bean/->clj (gobj/get emoji-data "emojis")))
       (group-by :name)))

(defn- <get-block
  [id]
  (db-async/<get-block (state/get-current-repo) id {:children? false}))

(defn- embed-target-id
  [embed]
  (cond
    (nil? embed) nil
    (uuid? embed) embed
    (number? embed) embed
    (and (string? embed) (not (string/blank? embed))) (string/trim embed)
    (map? embed) (or (:uuid embed) (:id embed) (get embed "uuid") (get embed "id"))
    :else embed))

(defn <resolve-embed-target
  "Resolve a plugin/HTTP API embed target (UUID, page name, entity id, or
  `{uuid}` / `{id}` map) to the entity's `:db/id`. Throws when the target is
  blank or missing so callers never write a dangling `:block/link`."
  [embed]
  (when (some? embed)
    (let [embed-id (embed-target-id embed)]
      (when (or (nil? embed-id)
                (and (string? embed-id) (string/blank? embed-id)))
        (throw (js/Error. (str "Embed target is empty: " (pr-str embed)))))
      (p/let [target (<get-block embed-id)]
        (if-let [db-id (:db/id target)]
          db-id
          (throw (js/Error. (str "Embed target not found: " embed-id))))))))

(defn- <resolve-batch-embeds
  [blocks]
  (reduce
   (fn [acc-p block]
     (p/let [acc acc-p
             _ (when (and (some? (:embed block))
                          (seq (:children block)))
                 (throw (js/Error. "An embed block cannot have children.")))
             link (when (contains? block :embed)
                    (<resolve-embed-target (:embed block)))
             children (when (seq (:children block))
                        (<resolve-batch-embeds (:children block)))]
       (conj acc
             (cond-> (dissoc block :embed)
               link (assoc :block/link link)
               children (assoc :children children)))))
   (p/resolved [])
   blocks))

(defn -get-property
  [^js plugin k]
  (when (and (string? k) (not (string/blank? (string/trim k))))
    (let [property-ident (api-block/get-db-ident-from-property-name k plugin)]
      (<get-block property-ident))))

(defn get-favorites
  []
  (p/let [favorites (page-handler/<get-favorites)]
    (sdk-utils/result->js favorites)))

(defn- batch-block-uuid
  "JSON callers can only send a block uuid as a string."
  [id]
  (cond
    (nil? id) (random-uuid)
    (uuid? id) id
    (and (string? id) (common-util/uuid-string? id)) (uuid id)
    :else (throw (ex-info (str "Invalid block uuid: " (pr-str id)) {:uuid id}))))

(defn- assign-batch-block-uuids
  [blocks]
  (mapv (fn [block]
          (cond-> (update block :uuid batch-block-uuid)
            (seq (:children block))
            (update :children assign-batch-block-uuids)))
        blocks))

(defn insert-batch-blocks
  [this target blocks opts]
  (p/let [blocks-with-embeds (<resolve-batch-embeds blocks)
          blocks' (assign-batch-block-uuids blocks-with-embeds)
          {:keys [sibling before schema]} opts
          flat-blocks (outliner-core/tree-vec-flatten blocks' :children)
          block-uuids (mapv :uuid flat-blocks)
          uuid->properties (let [blocks flat-blocks]
                             (when (some (fn [b] (seq (:properties b))) blocks)
                               (zipmap (map :uuid blocks)
                                       (map :properties blocks))))
          block (if before
                  (db-async/<get-block-sibling (state/get-current-repo) (:db/id target) :left)
                  target)
          sibling? (if (entity/page? block) false sibling)
          page-id (if (or (entity/page? block) (:block/name block))
                    (:db/id block)
                    (let [page (:block/page block)]
                      (if (map? page) (:db/id page) page)))
          _ (editor-handler/insert-block-tree-after-target
             (:db/id block) sibling? blocks' :markdown true)
          _ (when (seq uuid->properties)
              (p/doseq [id block-uuids]
                (when-let [properties (seq (uuid->properties id))]
                  (api-block/db-based-save-block-properties! {:block/uuid id} properties
                                                             {:plugin this
                                                              :page-id page-id
                                                              :schema schema}))))
          inserted (db-async/<get-blocks (state/get-current-repo) block-uuids)]
    (sdk-utils/result->js (keep :block inserted))))

(defn insert-block
  [this content properties schema opts]
  (p/let [embed-id (<resolve-embed-target (:embed opts))
          opts' (cond-> (dissoc opts :embed)
                  embed-id (assoc :other-attrs {:block/link embed-id}))
          new-block (editor-handler/api-insert-new-block! content opts')]
    (when (seq properties)
      (api-block/db-based-save-block-properties! new-block properties {:plugin this
                                                                       :schema schema}))
    (p/let [block (<get-block (:block/uuid new-block))]
      (sdk-utils/result->js block))))


(defn update-block
  [this block content opts]
  (when block
    (let [repo (state/get-current-repo)
          block-uuid (:block/uuid block)]
      (p/do!
       (when (seq (:properties opts))
         (api-block/db-based-save-block-properties! block (:properties opts)
                                                    {:plugin this
                                                     :schema (:schema opts)
                                                     :reset-property-values (:reset-property-values opts)}))
       (editor-handler/save-block! repo
                                   (sdk-utils/uuid-or-throw-error block-uuid) content
                                   (dissoc opts :properties))
        ;; update editing block content if the block is currently being edited
       (when (= block-uuid (some-> (state/get-edit-block) :block/uuid))
         (state/set-edit-content! content))))))

(defn get-property
  [k]
  (this-as this
           (p/let [prop (-get-property this k)
                   prop' (some-> prop
                                 (assoc :type (:logseq.property/type prop)))]
             (sdk-utils/result->js prop'))))

(defn ->cardinality
  [input]
  (let [valid-input #{"one" "many" "db.cardinality/one" "db.cardinality/many"}]
    (when-not (contains? valid-input input)
      (throw (ex-info "Invalid cardinality, choices: \"one\" or \"many\"" {:input input})))
    (let [result (keyword input)]
      (case result
        :one :db.cardinality/one
        :many :db.cardinality/many
        result))))

(defn- schema-type-check!
  [type]
  (let [valid-types #{:default :number :date :datetime :checkbox :url :node :asset :json :string}]
    (when-not (contains? valid-types type)
      (throw (ex-info (str "Invalid type, type should be one of: " valid-types) {:type type})))))

(defn- upsert-property-aux
  [this k schema opts]
  (p/let [k' (api-block/sanitize-user-property-name k)
          property-ident (api-block/get-db-ident-from-property-name k this)
          _ (api-block/ensure-property-upsert-control this property-ident k')
          schema (or (some-> schema
                             (update-keys #(if (contains? #{:public} %)
                                             (keyword (str (name %) "?")) %)))
                     {})
          _ (when (:type schema)
              (schema-type-check! (keyword (:type schema))))
          schema (cond-> schema
                   (string? (:cardinality schema))
                   (-> (assoc :db/cardinality (->cardinality (:cardinality schema)))
                     (dissoc :cardinality))

                   (boolean? (:hide schema))
                   (-> (assoc :logseq.property/hide? (:hide schema))
                     (dissoc :hide))

                   (string? (:type schema))
                   (-> (assoc :logseq.property/type (keyword (:type schema)))
                     (dissoc :type)))
          p (db-property-handler/upsert-property! property-ident schema
                                                  (assoc opts :property-name k'))]
    (<get-block (:db/id p))))

(defn upsert-property
  "schema:
    {:type :default | :number | :date | :datetime | :checkbox | :url | :node | :asset | :json | :string
     :cardinality :many | :one
     :hide? true
     :view-context :page
     :public? false}
  "
  [k ^js schema ^js opts]
  (this-as
   this
   (when-not (string/blank? k)
     (p/let [opts' (or (some-> opts bean/->clj) {})
             schema' (or (some-> schema bean/->clj) {})
             property (upsert-property-aux this k schema' opts')]
       (sdk-utils/result->js property)))))

(defn remove-property
  [k]
  (this-as
   this
   (p/let [property (-get-property this k)]
     (when property
       (if (api-block/plugin-property-key? (:db/ident property))
         (page-common-handler/<delete! (:block/uuid property) nil nil)
         (throw (ex-info "Plugins can only remove their own properties"
                         {:property k
                          :property-ident (:db/ident property)})))))))

(defn upsert-block-property
  [this block key' value {:keys [schema reset-property-values entity-id?]}]
  (let [opts {:plugin this
              :schema (when schema
                        {key schema})
              :reset-property-values reset-property-values
              :entity-id? entity-id?}]
    (api-block/db-based-save-block-properties! block {key' value} opts)))

(defn get-all-tags
  []
  (p/let [tags (db-async/<get-all-classes (state/get-current-repo)
                                          {:except-root-class? true})]
    (sdk-utils/result->js tags)))

(defn get-all-properties
  []
  (p/let [properties (db-async/<get-all-properties (state/get-current-repo) {})]
    (sdk-utils/result->js properties)))

(defn get-tag-objects
  [class-uuid-or-ident-or-title]
  (let [k (when-not (util/uuid-string? class-uuid-or-ident-or-title)
            (keyword (api-block/sanitize-user-property-name class-uuid-or-ident-or-title)))
        class-id (cond
                   (util/uuid-string? class-uuid-or-ident-or-title)
                   (sdk-utils/uuid-or-throw-error class-uuid-or-ident-or-title)

                   (qualified-keyword? k)
                   k

                   :else
                   class-uuid-or-ident-or-title)]
    (p/let [class (if (or (uuid? class-id) (qualified-keyword? class-id))
                    (<get-block class-id)
                    (db-async/<get-case-page (state/get-current-repo) class-id))]
      (when-not (entity/class? class)
        (throw (ex-info "Not a tag" {:input class-uuid-or-ident-or-title})))
      (if-not class
        (throw (ex-info (str "Tag not exists with id: " class-id) {}))
        (p/let [result (db-async/<get-class-objects-from-worker
                        (state/get-current-repo)
                        (:db/id class))]
          (sdk-utils/result->js result))))))

(defn create-tag [title ^js opts]
  (this-as this
           (when-not (string? title)
             (throw (ex-info "Tag title should be a string" {:title title})))
           (when (string/blank? title)
             (throw (ex-info "Tag title shouldn't be empty" {:title title})))
           (when (text/namespace-page? title)
             (throw (ex-info "Tag title shouldn't include forward slash" {:title title})))
           (p/let [opts (bean/->clj opts)
                   class-ident-namespace (api-block/resolve-class-prefix-for-db this)
                   opts' (cond-> (assoc opts
                                        :redirect? false
                                        :class-ident-namespace class-ident-namespace)
                           (and (string? (:uuid opts))
                                (common-util/uuid-string? (:uuid opts)))
                           (update :uuid uuid))
                   tag-properties (:tagProperties opts)
                   tag (db-page-handler/<create-class! title opts')
                   properties (when (seq tag-properties)
                                 (p/all (map
                                           (fn [{:keys [name schema properties]}]
                                             (let [property-ident (api-block/get-db-ident-from-property-name name this)]
                                               (p/let [property-entity (<get-block property-ident)]
                                                 (or property-entity    ; property exists already
                                                     (upsert-property-aux this name schema {:properties properties})))))
                                        tag-properties)))]
             (when (seq properties)
               (db-property-handler/set-block-property! (:db/id tag)
                                                        :logseq.property.class/properties
                                                        (map :db/id properties)))
             (p/let [tag (<get-block (:db/id tag))]
               (sdk-utils/result->js tag)))))

(defn- throw-error-if-not-tag!
  [tag tag-id]
  (when-not (entity/class? tag)
    (throw (ex-info (str "Not a tag: " tag-id)
                    {:tag tag}))))

(defn add-tag-extends [tag-id extend-id]
  (p/let [tag (db-async/<get-block (state/get-current-repo) tag-id)
          extend (db-async/<get-block (state/get-current-repo) extend-id)]
    (throw-error-if-not-tag! tag tag-id)
    (throw-error-if-not-tag! extend extend-id)
    (when (ldb/built-in? tag)
      (throw (ex-info "Built-in tag's extends can't be modified" {:tag tag})))
    (db-property-handler/set-block-property! (:db/id tag)
                                             :logseq.property.class/extends
                                             (:db/id extend))))

(defn remove-tag-extends [tag-id extend-id]
  (p/let [tag (db-async/<get-block (state/get-current-repo) tag-id)
          extend (db-async/<get-block (state/get-current-repo) extend-id)]
    (throw-error-if-not-tag! tag tag-id)
    (throw-error-if-not-tag! extend extend-id)
    (when (ldb/built-in? tag)
      (throw (ex-info "Built-in tag's extends can't be modified" {:tag tag})))
    (db-property-handler/delete-property-value! (:db/id tag)
                                                :logseq.property.class/extends
                                                (:db/id extend))))

(defn- resolve-eid [^js plugin uuid-or-ident-or-title prefix-resolver]
  (let [eid (if (number? uuid-or-ident-or-title)
              uuid-or-ident-or-title
              (let [title-or-ident (-> (if-not (string? uuid-or-ident-or-title)
                                         (str uuid-or-ident-or-title)
                                         uuid-or-ident-or-title)
                                       (string/replace #"^:+" ""))]
                (if (text/namespace-page? title-or-ident)
                  (keyword title-or-ident)
                  (if (util/uuid-string? title-or-ident)
                    (sdk-utils/uuid-or-throw-error title-or-ident)
                    (keyword (prefix-resolver plugin) title-or-ident)))))]
    eid))

(defn resolve-tag-eid [this class-uuid-or-ident-or-title]
  (resolve-eid this class-uuid-or-ident-or-title
               api-block/resolve-class-prefix-for-db))

(defn resolve-property-eid [this prop-uuid-or-ident-or-title]
  (resolve-eid this prop-uuid-or-ident-or-title
               api-block/resolve-property-prefix-for-db))

(defn- get-tags [name]
  (db-async/<get-tags-by-name (state/get-current-repo) name))

(defn- direct-entity-ref?
  "UUIDs, entity ids, and qualified idents. Bare titles are not rewritten to a plugin ident."
  [id]
  (or (uuid? id)
      (number? id)
      (qualified-keyword? id)
      (and (string? id)
           (let [s (string/replace id #"^:+" "")]
             (or (util/uuid-string? s)
                 (text/namespace-page? s))))))

(defn- class-entity
  [entity]
  (when (entity/class? entity) entity))

(defn- property-entity
  [entity]
  (when (entity/property? entity) entity))

(defn- pick-title-match
  [entities title]
  (or (when (string? title)
        (some (fn [entity]
                (when (= title (:block/title entity))
                  entity))
              entities))
      (first entities)))

(defn- <resolve-tag-entity
  "Resolve a tag by ident, uuid, or case-sensitive title.

  Bare titles look up an exact class, not a synthesized plugin ident. A
  same-titled ordinary page from get-case-page does not hide the tag."
  [this tag-id]
  (p/let [repo (state/get-current-repo)
          tag-by-ref (when (direct-entity-ref? tag-id)
                       (<get-block (resolve-tag-eid this tag-id)))
          class-by-ref (class-entity tag-by-ref)
          page (when-not class-by-ref
                 (when (string? tag-id)
                   (db-async/<get-case-page repo tag-id)))
          class-by-title (class-entity page)
          tags-by-name (when-not (or class-by-ref class-by-title)
                         (when (string? tag-id)
                           (get-tags tag-id)))]
    (or class-by-ref
        class-by-title
        (pick-title-match (filter entity/class? tags-by-name) tag-id))))

(defn- <resolve-property-entity
  "Resolve a property by ident, uuid, or case-sensitive title.

  Short names still prefer the caller's plugin ident. A same-titled page
  is not returned as a property."
  [this property-id-or-name]
  (p/let [repo (state/get-current-repo)
          eid (resolve-property-eid this property-id-or-name)
          property-by-eid (<get-block eid)
          property-by-case (when-not (property-entity property-by-eid)
                             (when (string? property-id-or-name)
                               (db-async/<get-case-page repo property-id-or-name)))]
    (or (property-entity property-by-eid)
        (property-entity property-by-case))))

(defn get-tag [class-uuid-or-ident-or-title]
  (this-as this
           (p/let [tag (<resolve-tag-entity this class-uuid-or-ident-or-title)]
             (when (entity/class? tag)
               (sdk-utils/result->js tag)))))

(defn get-tags-by-name [name]
  (p/let [tags (get-tags name)]
    (sdk-utils/result->js tags)))

(defn tag-add-property [tag-id property-id-or-name]
  (this-as this
           (p/let [tag (<resolve-tag-entity this tag-id)
                   property (<resolve-property-entity this property-id-or-name)]
             (when-not (entity/class? tag) (throw (ex-info "Not a valid tag" {:tag tag-id})))
             (when-not (entity/property? property) (throw (ex-info "Not a valid property" {:property property-id-or-name})))
             (when (and (not (ldb/public-built-in-property? property))
                        (ldb/built-in? property))
               (throw (ex-info "This is a private built-in property that can't be used." {:value property})))
             (p/do!
              (db-property-handler/class-add-property! (:db/id tag) (:db/ident property))
              (p/let [tag' (<get-block (:db/id tag))]
                (sdk-utils/result->js tag'))))))

(defn tag-remove-property [tag-id property-id-or-name]
  (this-as this
           (p/let [tag (<resolve-tag-entity this tag-id)
                   property (<resolve-property-entity this property-id-or-name)]
             (when-not (entity/class? tag) (throw (ex-info "Not a valid tag" {:tag tag-id})))
             (when-not (entity/property? property) (throw (ex-info "Not a valid property" {:property property-id-or-name})))
             (p/do!
              (db-property-handler/class-remove-property! (:db/id tag) (:db/ident property))
              (p/let [tag' (<get-block (:db/id tag))]
                (sdk-utils/result->js tag'))))))

(defn add-block-tag [id-or-name tag-id]
  (this-as this
           (p/let [repo (state/get-current-repo)
                   block (db-async/<get-block repo id-or-name)
                   tag-eid (resolve-tag-eid this tag-id)
                   tag-by-eid (db-async/<get-block repo tag-eid)
                   tag (or tag-by-eid (db-async/<get-block repo tag-id))]
             (when-not (entity/class? tag)
               (throw (ex-info (str "Not a tag: " tag-id)
                               {:tag (pr-str tag)})))
             (when (and tag block)
               (db-page-handler/add-tag repo (:db/id block) tag)))))

(defn remove-block-tag [id-or-name tag-id]
  (this-as this
           (p/let [repo (state/get-current-repo)
                   block (db-async/<get-block repo id-or-name)
                   tag-eid (resolve-tag-eid this tag-id)
                   tag-by-eid (db-async/<get-block repo tag-eid)
                   tag (or tag-by-eid (db-async/<get-block repo tag-id))]
             (when-not (entity/class? tag)
               (throw (ex-info (str "Not a tag: " tag-id)
                               {:tag tag})))
             (when (and block tag)
               (db-property-handler/delete-property-value!
                (:db/id block) :block/tags (:db/id tag))))))

(defn set-block-icon
  [block-id icon-type icon-name]
  (when-not (contains? #{"tabler-icon" "emoji"} icon-type)
    (throw (ex-info "icon-type should be one of [tabler-icon, emoji]" {:icon-type icon-type})))
  (when (or (not (string? icon-name))
            (string/blank? icon-name))
    (throw (ex-info "icon-name should be a non-blank string" {:icon-name icon-name})))
  (when (= icon-type "emoji")
    (when-not (name->emoji icon-name)
      (throw (ex-info (str "Can't find emoji for " icon-name) {}))))
  (p/let [repo (state/get-current-repo)
          block (db-async/<get-block repo block-id)]
    (db-property-handler/set-block-property! (:db/id block)
                                             :logseq.property/icon
                                             {:type (keyword icon-type)
                                              :id (if (= icon-type "emoji")
                                                    (:id (first (name->emoji icon-name)))
                                                    icon-name)})))

(defn remove-block-icon
  [block-id]
  (p/let [repo (state/get-current-repo)
          block (db-async/<get-block repo block-id)]
    (db-property-handler/remove-block-property! (:block/uuid block)
                                                :logseq.property/icon)))

(defn- block-identity->uuid
  [block-identity]
  (let [block-uuid (if (map? block-identity)
                     (:uuid block-identity)
                     block-identity)]
    (sdk-utils/uuid-or-throw-error block-uuid)))

(defn add-property-value-choices [property-id ^js choices]
  (when-let [values (and property-id (bean/->clj choices))]
    (p/let [property (<get-block (block-identity->uuid (bean/->clj property-id)))]
      (when-not (entity/property? property)
        (throw (ex-info "Not a valid property" {:property property-id})))
      (db-property-handler/add-existing-values-to-closed-values!
       (:db/ident property)
       (mapv block-identity->uuid values)))))

(defn set-property-node-tags [property-id ^js tag-ids]
  (let [tag-ids (and property-id (seq (bean/->clj tag-ids)))]
    (p/let [repo (state/get-current-repo)
            property (db-async/<get-block repo property-id)]
      (when-not (entity/property? property)
        (throw (ex-info "Not a valid property" {:property property-id})))

      (doseq [tag-id tag-ids]
        (when-not (number? tag-id)
          (throw (ex-info "Tag id should be a number" {:tag-id tag-id}))))

      (db-property-handler/set-block-property!
       (:db/id property) :logseq.property/classes tag-ids))))
