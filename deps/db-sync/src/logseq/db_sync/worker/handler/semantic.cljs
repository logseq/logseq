(ns logseq.db-sync.worker.handler.semantic
  (:require [clojure.string :as string]
            [datascript.core :as d]
            [logseq.common.util :as common-util]
            [logseq.common.util.date-time :as date-time-util]
            [logseq.common.util.page-ref :as page-ref]
            [logseq.db :as ldb]
            [logseq.db-sync.common :as common]
            [logseq.db-sync.storage :as storage]
            [logseq.db-sync.worker.asset-link :as asset-link]
            [logseq.db-sync.worker.handler.assets :as assets-handler]
            [logseq.db-sync.worker.handler.e2ee :as e2ee-handler]
            [logseq.db-sync.worker.http :as http]
            [logseq.db-sync.worker.ws :as ws]
            [logseq.db.frontend.asset :as db-asset]
            [logseq.db.frontend.content :as db-content]
            [logseq.db.frontend.db :as db-db]
            [logseq.db.frontend.entity-util :as entity-util]
            [logseq.db.frontend.property.type :as db-property-type]
            [logseq.outliner.core :as outliner-core]
            [logseq.outliner.page :as outliner-page]
            [logseq.outliner.pipeline :as outliner-pipeline]
            [logseq.outliner.property :as outliner-property]
            [logseq.outliner.tree :as otree]
            [promesa.core :as p]))

(def ^:private default-limit 50)
(def ^:private max-limit 200)

(defn- ensure-conn! [^js self]
  (when-not (true? (.-schema-ready self))
    (storage/init-schema! (.-sql self))
    (set! (.-schema-ready self) true))
  (when-not (.-conn self)
    (set! (.-conn self) (storage/open-conn (.-sql self))))
  (.-conn self))

(defn- uuid-string [value]
  (when value (str value)))

(defn- page? [entity]
  (or (ldb/internal-page? entity) (ldb/journal? entity)))

(defn- asset? [entity]
  (string? (:logseq.property.asset/type entity)))

(defn- entity-ident [entity]
  (when-let [ident (:db/ident entity)]
    (str (namespace ident) "/" (name ident))))

(defn- tag? [entity]
  (ldb/class? entity))

(defn- property? [entity]
  (ldb/property? entity))

(defn- block-kind [entity]
  (cond
    (asset? entity) "asset"
    (property? entity) "property"
    (tag? entity) "tag"
    (page? entity) "page"
    :else "block"))

(defn- block-response [block]
  (cond-> {:uuid (uuid-string (:block/uuid block))
           :kind (block-kind block)
           :title (:block/title block)
           :order (:block/order block)}
    (:block/parent block) (assoc :parent-id (uuid-string (:block/uuid (:block/parent block))))
    (:block/page block) (assoc :page-id (uuid-string (:block/uuid (:block/page block))))
    (seq (:block/children block)) (assoc :children (mapv block-response (:block/children block)))))

(defn- tag-response [entity]
  {:uuid (uuid-string (:block/uuid entity))
   :ident (entity-ident entity)
   :title (:block/title entity)})

(defn- property-choice-response [entity]
  {:uuid (uuid-string (:block/uuid entity))
   :ident (entity-ident entity)
   :title (:block/title entity)
   :value (:logseq.property/value entity)})

(defn- property-response [entity]
  (cond-> {:uuid (uuid-string (:block/uuid entity))
           :ident (entity-ident entity)
           :title (:block/title entity)
           :type (some-> (:logseq.property/type entity) name)
           :cardinality (some-> (:db/cardinality entity) name)}
    (seq (:block/_closed-value-property entity))
    (assoc :choices (mapv property-choice-response (:block/_closed-value-property entity)))))

(defn- asset-response [entity]
  {:uuid (uuid-string (:block/uuid entity))
   :title (:block/title entity)
   :type (:logseq.property.asset/type entity)
   :size (:logseq.property.asset/size entity)
   :checksum (:logseq.property.asset/checksum entity)})

(defn- entities-by-avet [db attribute & [value]]
  (->> (if (some? value)
         (d/datoms db :avet attribute value)
         (d/datoms db :avet attribute))
       (map #(d/entity db (:e %)))
       (remove entity-util/hidden?)))

(defn- parse-limit [url]
  (let [raw (.get (.-searchParams url) "limit")
        parsed (when raw (js/parseInt raw 10))]
    (cond
      (nil? raw) default-limit
      (or (js/isNaN parsed) (not (pos? parsed))) nil
      :else (min parsed max-limit))))

(def ^:private text-encoder (js/TextEncoder.))
(def ^:private text-decoder (js/TextDecoder.))

(defn- encode-cursor [key]
  (let [payload (.encode text-encoder (js/JSON.stringify (clj->js key)))
        binary (.join (.map (js/Array.from payload) #(js/String.fromCharCode %)) "")]
    (js/btoa binary)))

(defn- decode-cursor [value]
  (when value
    (try
      (let [binary (js/atob value)
            payload (js/Uint8Array.from (js/Array.from binary #(.charCodeAt % 0)))
            decoded (js->clj (js/JSON.parse (.decode text-decoder payload)))]
        (when (and (vector? decoded) (= 2 (count decoded)) (every? string? decoded)) decoded))
      (catch :default _ nil))))

(defn- sort-key [item]
  [(or (:order item) (:block/order item)
       (string/lower-case (or (:title item) (:block/title item) "")))
   (str (or (:uuid item) (:block/uuid item) ""))])

(defn- paginate [items limit cursor]
  (let [sorted (sort-by sort-key items)
        remaining (if cursor (drop-while #(not (pos? (compare (sort-key %) cursor))) sorted) sorted)
        selected (vec (take (inc limit) remaining))
        more? (> (count selected) limit)
        page (vec (take limit selected))]
    (cond-> {:items page}
      more? (assoc :next-cursor (encode-cursor (sort-key (last page)))))))

(defn- paginate-bounded [items limit cursor]
  (let [selected (reduce (fn [selected item]
                           (if (or (nil? cursor)
                                   (pos? (compare (sort-key item) cursor)))
                             (->> (conj selected item)
                                  (sort-by sort-key)
                                  (take (inc limit))
                                  vec)
                             selected))
                         []
                         items)
        more? (> (count selected) limit)
        page (vec (take limit selected))]
    (cond-> {:items page}
      more? (assoc :next-cursor (encode-cursor (sort-key (last page)))))))

(defn- pagination-options [url]
  (let [raw-cursor (.get (.-searchParams url) "cursor")]
    {:limit (parse-limit url)
     :raw-cursor raw-cursor
     :cursor (decode-cursor raw-cursor)}))

(defn- parse-timestamp [raw]
  (cond
    (nil? raw) nil
    (not (re-matches #"\d+" raw)) ::invalid
    :else (js/parseInt raw 10)))

(defn- time-filter-options [url]
  (let [created-after (parse-timestamp (.get (.-searchParams url) "created-after"))
        updated-after (parse-timestamp (.get (.-searchParams url) "updated-after"))]
    {:created-after created-after
     :updated-after updated-after
     :invalid? (or (= ::invalid created-after) (= ::invalid updated-after))}))

(defn- after-time-filters? [entity {:keys [created-after updated-after]}]
  (and (or (nil? created-after)
           (and (number? (:block/created-at entity))
                (> (:block/created-at entity) created-after)))
       (or (nil? updated-after)
           (and (number? (:block/updated-at entity))
                (> (:block/updated-at entity) updated-after)))))

(defn- paginated-response
  ([url response-key items]
   (paginated-response url response-key items identity))
  ([url response-key items response-fn]
   (paginated-response url response-key items response-fn paginate))
  ([url response-key items response-fn paginate-fn]
   (let [{:keys [limit raw-cursor cursor]} (pagination-options url)
         time-filters (time-filter-options url)]
     (cond
       (nil? limit) (http/bad-request "invalid limit")
       (and raw-cursor (nil? cursor)) (http/bad-request "invalid cursor")
       (:invalid? time-filters) (http/bad-request "invalid time filter")
       :else (let [items (filter #(after-time-filters? % time-filters) items)
                   {:keys [items next-cursor]} (paginate-fn items limit cursor)]
               (http/json-response nil (cond-> {response-key (mapv response-fn items)}
                                         next-cursor (assoc :next-cursor next-cursor))))))))

(defn- indexed-reference-response
  ([db url response-key attribute target-id]
   (indexed-reference-response db url response-key attribute target-id {}))
  ([db url response-key attribute target-id {:keys [entity-filter response-fn]
                                              :or {entity-filter (constantly true)
                                                   response-fn block-response}}]
  (let [{:keys [limit raw-cursor cursor]} (pagination-options url)
        time-filters (time-filter-options url)
        cursor-e (when (= "entity-id" (first cursor))
                   (js/parseInt (second cursor) 10))]
    (cond
      (nil? limit) (http/bad-request "invalid limit")
      (and raw-cursor (or (nil? cursor) (js/isNaN cursor-e))) (http/bad-request "invalid cursor")
      (:invalid? time-filters) (http/bad-request "invalid time filter")
      :else
      (let [datoms (cond->> (d/datoms db :avet attribute target-id)
                     cursor-e (drop-while #(<= (:e %) cursor-e))
                     true (remove #(entity-util/hidden? (d/entity db (:e %))))
                     true (filter #(after-time-filters? (d/entity db (:e %)) time-filters))
                     true (filter #(entity-filter (d/entity db (:e %)))))
            selected (vec (take (inc limit) datoms))
            more? (> (count selected) limit)
            page (take limit selected)]
        (http/json-response
         nil
         (cond-> {response-key (mapv #(response-fn (d/entity db (:e %))) page)}
           more? (assoc :next-cursor
                        (encode-cursor ["entity-id" (str (:e (last page)))])))))))))

(defn- find-entity [db id]
  (when-let [parsed (try (uuid id) (catch :default _ nil))]
    (d/entity db [:block/uuid parsed])))

(defn- find-visible-entity [db id]
  (when-let [entity (find-entity db id)]
    (when-not (entity-util/hidden? entity) entity)))

(defn- page-root-blocks [db page]
  (let [page-id (:db/id page)]
    (->> (d/datoms db :avet :block/page page-id)
         (filter #(seq (d/datoms db :eavt (:e %) :block/parent page-id)))
         (map #(:e %))
         (map #(d/pull db [:db/id :block/uuid :block/title :block/order
                         :block/created-at :block/updated-at
                         :logseq.property/hide? :logseq.property/deleted-at
                         {:block/parent [:db/id :block/uuid]}
                         {:block/page [:db/id :block/uuid]}]
                    %))
         (remove entity-util/hidden?))))

(def ^:private page-block-pull-keys
  [:db/id :block/uuid :block/title :block/order
   :logseq.property/hide? :logseq.property/deleted-at
   {:block/parent [:db/id :block/uuid]}
   {:block/page [:db/id :block/uuid]}])

(defn- page-block-tree [db root]
  (let [blocks (->> (ldb/get-block-and-children db (:block/uuid root))
                    (remove #(entity-util/hidden? (d/entity db (:db/id %)))))]
    (some->> blocks
             (map #(d/pull db page-block-pull-keys (:db/id %)))
             (otree/non-consecutive-blocks->vec-tree)
             first
             block-response)))

(defn- paginated-page-blocks-response [db page url]
  (let [{:keys [limit raw-cursor cursor]} (pagination-options url)
        time-filters (time-filter-options url)]
    (cond
      (nil? limit) (http/bad-request "invalid limit")
      (and raw-cursor (nil? cursor)) (http/bad-request "invalid cursor")
      (:invalid? time-filters) (http/bad-request "invalid time filter")
      :else
      (let [{roots :items next-cursor :next-cursor}
            (paginate (filter #(after-time-filters? % time-filters)
                              (page-root-blocks db page))
                      limit
                      cursor)]
        (http/json-response
         nil
         (cond-> {:blocks (mapv #(page-block-tree db %) roots)}
           next-cursor (assoc :next-cursor next-cursor)))))))

(defn- non-blank-string? [v]
  (and (string? v) (seq v)))

(defn- body-clj [request]
  (-> (p/let [body (common/read-json request)]
        (when body (js->clj body :keywordize-keys true)))
      ;; Malformed JSON reads as nil so existing missing-field checks 400
      ;; instead of bubbling a SyntaxError up as a 500.
      (p/catch (fn [_] nil))))

(defn- broadcast-change! [^js self]
  (ws/broadcast! self nil {:type "changed" :t (storage/get-t (.-sql self))}))

(defn- list-pages [db]
  (->> [:logseq.class/Page :logseq.class/Journal]
       (keep #(d/entid db %))
       (mapcat #(entities-by-avet db :block/tags %))))

(defn- page-ref-values [title]
  (when (string? title)
    (->> (re-seq page-ref/page-ref-re title)
         (map (comp string/trim second))
         (remove string/blank?)
         distinct)))

(defn- integer-string? [value]
  (boolean (re-matches #"-?\d+" value)))

(defn- resolve-page-ref! [conn value]
  (cond
    (common-util/uuid-string? value)
    (when-let [entity (d/entity @conn [:block/uuid (uuid value)])]
      {:block/uuid (:block/uuid entity)
       :block/title value})

    (integer-string? value)
    (when-let [entity (d/entity @conn (js/parseInt value 10))]
      {:block/uuid (:block/uuid entity)
       :block/title value})

    :else
    (let [page (or (ldb/get-page @conn value)
                   (let [[_ page-id] (outliner-page/create! conn value {})]
                     (d/entity @conn [:block/uuid page-id])))]
      {:block/uuid (:block/uuid page)
       :block/title (:block/title page)})))

(defn- existing-ref-uuid [db id]
  (when (and (string? id) (common-util/uuid-string? id))
    (when-let [entity (d/entity db [:block/uuid (uuid (string/lower-case id))])]
      (:block/uuid entity))))

(defn- refs-error [db e2ee? owner]
  (when (and e2ee? (contains? owner :refs))
    (let [refs (:refs owner)]
      (cond
        (not (sequential? refs)) "invalid refs"
        (not (every? #(existing-ref-uuid db %) refs)) "invalid refs"))))

(defn- nodes-refs-error [db e2ee? nodes]
  (some (fn [node]
          (or (refs-error db e2ee? node)
              (nodes-refs-error db e2ee? (:children node))))
        nodes))

(defn- explicit-ref-lookups [refs]
  (->> refs
       (keep (fn [id]
               (when (and (string? id) (common-util/uuid-string? id))
                 [:block/uuid (uuid (string/lower-case id))])))
       distinct
       vec))

(defn- replace-title-refs! [conn block-uuid refs]
  (let [block (d/entity @conn [:block/uuid block-uuid])
        eid (:db/id block)
        content (set (outliner-pipeline/block-content-refs @conn block))
        structured (remove content (outliner-pipeline/db-rebuild-block-refs @conn block))
        title (keep (fn [lookup] (:db/id (d/entity @conn lookup)))
                    (explicit-ref-lookups refs))
        next-refs (distinct (concat structured title))]
    (ldb/transact! conn
                   (into [[:db/retract eid :block/refs]]
                         (map (fn [id] [:db/add eid :block/refs id]) next-refs)))))

(defn- prepare-block-title! [conn e2ee? title refs]
  ;; E2EE titles are opaque ciphertext packages — they contain no resolvable
  ;; [[refs]] (and transit punctuation must never be parsed as refs). Clients
  ;; send the referenced UUIDs in `refs`; the server cannot read ciphertext.
  (if e2ee?
    (cond-> {:block/title title}
      (seq refs) (assoc :block/refs (explicit-ref-lookups refs)))
    (let [extracted (->> (page-ref-values title)
                         (keep #(resolve-page-ref! conn %))
                         (reduce (fn [result ref]
                                   (assoc result (:block/uuid ref) ref)) {})
                         vals
                         vec)]
      {:block/title (db-content/title-ref->id-ref title extracted :replace-tag? false)
       :block/refs (mapv #(vector :block/uuid (:block/uuid %)) extracted)})))

(defn- valid-tree-identities? [db target nodes]
  (let [seen (atom #{})
        valid-id? (fn [id]
                    (and (string? id)
                         (re-matches #"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}" id)))]
    (letfn [(valid-node? [parent-id node]
              (let [id (:uuid node)
                    parsed (when (and id (valid-id? id)) (uuid (string/lower-case id)))
                    existing (when parsed (d/entity db [:block/uuid parsed]))]
                (and (non-blank-string? (:title node))
                     (or (not (contains? node :uuid))
                         (and parsed (not (contains? @seen parsed))
                              (do (swap! seen conj parsed) true)))
                     (or (nil? existing)
                         (and (= "block" (block-kind existing))
                              (= parent-id (get-in existing [:block/parent :block/uuid]))))
                     (or (not (contains? node :children))
                         (and (sequential? (:children node))
                              (every? #(valid-node? parsed %) (:children node)))))))]
      (and (sequential? nodes) (seq nodes)
           (every? #(valid-node? (:block/uuid target) %) nodes)))))

(defn- tree-block [conn e2ee? node]
  (let [id (if-let [value (:uuid node)] (uuid (string/lower-case value)) (random-uuid))]
    (if (d/entity @conn [:block/uuid id])
      {:block/uuid id}
      (assoc (prepare-block-title! conn e2ee? (:title node) (:refs node)) :block/uuid id))))

(defn- insert-tree! [conn target nodes position e2ee?]
  (let [nodes (vec nodes)
        blocks (mapv #(tree-block conn e2ee? %) nodes)
        fresh (filterv #(nil? (d/entity @conn [:block/uuid (:block/uuid %)])) blocks)]
    (when (seq fresh)
      (outliner-core/insert-blocks! conn fresh target
                                   {:sibling? false :top? (= position "prepend")
                                     :bottom? (not= position "prepend") :keep-uuid? true}))
    (mapv (fn [node block]
            (let [existing (d/entity @conn [:block/uuid (:block/uuid block)])
                  children (when (seq (:children node))
                             (insert-tree! conn existing (:children node) "append" e2ee?))]
              (cond-> {:uuid (str (:block/uuid existing)) :title (:block/title existing)}
                (seq children) (assoc :children children))))
          nodes blocks)))

(defn- today-journal-day []
  (let [now (js/Date.)]
    (+ (* (.getFullYear now) 10000) (* (inc (.getMonth now)) 100) (.getDate now))))

(defn- ensure-today-page! [conn]
  (let [day (today-journal-day)]
    (or (ldb/get-journal-page-by-day @conn day)
        (let [formatter (:logseq.property.journal/title-format (d/entity @conn :logseq.class/Journal))
              title (date-time-util/int->journal-title day formatter)
              [_ page-id] (outliner-page/create! conn title {:journal? true :today-journal? true})]
          (d/entity @conn [:block/uuid page-id])))))

(defn- resolve-property-ident [db value]
  (or (when-let [entity (find-entity db value)] (:db/ident entity))
      (when (string? value)
        (let [ident (keyword value)]
          (or (when (d/entity db ident) ident)
              (some->> (d/datoms db :avet :block/title value)
                       (map #(d/entity db (:e %)))
                       (filter property?)
                       first
                       :db/ident))))))

(defn- resolve-mutable-property-ident [db value e2ee?]
  (let [ident (resolve-property-ident db value)]
    (when-not (and e2ee? (contains? #{:block/title :block/name} ident))
      ident)))

(defn- resolve-property [db value]
  (when-let [ident (resolve-property-ident db value)]
    (let [property (d/entity db ident)]
      (when-not (entity-util/hidden? property)
        property))))

(def ^:private allowed-property-types
  (into (set db-property-type/user-built-in-property-types)
        db-property-type/user-allowed-internal-property-types))

(def ^:private allowed-cardinalities
  #{:db.cardinality/one :db.cardinality/many})

(defn- valid-property-schema? [{:keys [type cardinality]}]
  (and (or (nil? type)
           (and (string? type) (contains? allowed-property-types (keyword type))))
       (or (nil? cardinality)
           (and (string? cardinality) (contains? allowed-cardinalities (keyword cardinality))))))

(def ^:private task-status-idents
  {"todo" :logseq.property/status.todo
   "doing" :logseq.property/status.doing
   "in-review" :logseq.property/status.in-review
   "done" :logseq.property/status.done
   "canceled" :logseq.property/status.canceled
   "backlog" :logseq.property/status.backlog})

(def ^:private task-priority-idents
  {"low" :logseq.property/priority.low
   "medium" :logseq.property/priority.medium
   "high" :logseq.property/priority.high
   "urgent" :logseq.property/priority.urgent})

(def ^:private property-choice-aliases
  {:logseq.property/status task-status-idents
   :logseq.property/priority task-priority-idents})

(defn- resolve-ref-entity [db property-ident value]
  (let [value (if (string? value)
                (get-in property-choice-aliases
                        [property-ident (string/lower-case value)] value)
                value)
        entity (cond
                 (number? value) (d/entity db value)
                 (qualified-keyword? value) (d/entity db value)
                 (and (string? value) (common-util/uuid-string? value))
                 (d/entity db [:block/uuid (uuid value)])
                 (string? value)
                 (or (d/entity db (keyword value))
                     (some->> (d/datoms db :avet :block/title value)
                              (map #(d/entity db (:e %)))
                              (filter #(if (= property-ident :block/tags)
                                         (entity-util/class? %)
                                         true))
                              first))
                 :else nil)]
    (when (and entity
               (or (not= property-ident :block/tags) (entity-util/class? entity)))
      (:db/id entity))))

(defn- prepare-ref-property-value [db property-ident value e2ee?]
  (let [property (d/entity db property-ident)]
    (or (resolve-ref-entity db property-ident value)
        (when (and (not e2ee?)
                   (= :url (:logseq.property/type property))
                   (empty? (:block/_closed-value-property property))
                   (db-property-type/url? value))
          value))))

(defn- prepare-property-value [db property-ident value e2ee?]
  (let [property (d/entity db property-ident)]
    (if-not (= :db.type/ref (:db/valueType property))
      {:value value}
      (let [many-input? (or (sequential? value) (set? value))
            values (if many-input? value [value])
            resolved (mapv #(prepare-ref-property-value db property-ident % e2ee?) values)]
        (if (every? some? resolved)
          {:value (if many-input? resolved (first resolved))}
          {:error (if (= property-ident :block/tags)
                    "property value must resolve to an existing class by UUID, ident, or title"
                    "property value must resolve to an existing entity by UUID, ident, or title")})))))

(defn- set-prepared-property! [conn block-id property-ident value reset-existing-values?]
  (cond
    (not (coll? value))
    (outliner-property/set-block-property! conn block-id property-ident value)

    reset-existing-values?
    (if (seq value)
      (outliner-property/batch-set-property! conn [block-id] property-ident value {:entity-id? true})
      (outliner-property/remove-block-property! conn block-id property-ident))

    :else
    (doseq [item value]
      (outliner-property/batch-set-property! conn [block-id] property-ident item {:entity-id? true}))))

(defn- task-response [task]
  (cond-> (block-response task)
    (:logseq.property/status task)
    (assoc :status (property-choice-response (:logseq.property/status task)))
    (:logseq.property/priority task)
    (assoc :priority (property-choice-response (:logseq.property/priority task)))
    (:logseq.property/scheduled task) (assoc :scheduled (:logseq.property/scheduled task))
    (:logseq.property/deadline task) (assoc :deadline (:logseq.property/deadline task))))

(defn- resolve-property-choice [db property-ident aliases selector]
  (let [selector (get aliases selector selector)
        choice-id (resolve-ref-entity db property-ident selector)
        choice (when choice-id (d/entity db choice-id))
        property-id (d/entid db property-ident)]
    (when (and choice-id
               (some #(= property-id (:v %))
                     (d/datoms db :eavt choice-id :block/closed-value-property)))
      choice)))

(defn- search-result-response [entity]
  (let [kind (block-kind entity)
        type (case kind "tag" "tags" "property" "properties" "asset" "assets" "blocks")
        response (case kind
                   "tag" (tag-response entity)
                   "property" (property-response entity)
                   "asset" (asset-response entity)
                   (block-response entity))]
    (assoc response :resource type)))

(defn- search-results [db query types]
  (let [needle (string/lower-case query)
        enabled (if (seq types) (set (string/split types #",")) #{"blocks" "tags" "properties" "assets"})
        title-matches (keep (fn [datom]
                              (try
                                (when (string/includes? (string/lower-case (:v datom)) needle)
                                  (:e datom))
                                (catch :default _
                                  nil)))
                            (d/datoms db :avet :block/title))]
    (->> title-matches
         (map #(d/entity db %))
         (remove entity-util/hidden?)
         (filter (fn [entity]
                   (let [kind (block-kind entity)
                         type (case kind "tag" "tags" "property" "properties" "asset" "assets" "blocks")]
                     (and (contains? enabled type)
                          (string/includes? (string/lower-case (or (:block/title entity) "")) needle))))))))

(defn- request-creator [request e2ee?]
  (when-let [encoded (.get (.-headers request) "x-logseq-sync-actor")]
    (let [claims (js/JSON.parse (js/decodeURIComponent encoded))]
      {:uuid (uuid (aget claims "sub"))
       :username (if e2ee? "" (aget claims "cognito:username"))
       :email (aget claims "email")})))

(defn- created-by-tx [before after datoms creator]
  (let [targets (into #{}
                      (keep (fn [datom]
                              (when (:added datom)
                                (let [old (d/entity before (:e datom))
                                      node (d/entity after (:e datom))]
                                  (when (and (:block/uuid node)
                                             (or (and (= :block/uuid (:a datom))
                                                      (nil? (:block/uuid old))
                                                      (nil? (:logseq.property/created-by-ref node)))
                                                 (and (= :block/title (:a datom))
                                                      (non-blank-string? (:v datom))
                                                      (string/blank? (:block/title old)))))
                                    (:e datom)))))) datoms)
        existing (d/entity after [:block/uuid (:uuid creator)])
        actor-id (or (:db/id existing) "semantic-created-by")
        now (.now js/Date)]
    (when (seq targets)
      (cond-> (mapv (fn [id] [:db/add id :logseq.property/created-by-ref actor-id]) targets)
        (nil? existing)
        (conj {:db/id actor-id :block/uuid (:uuid creator)
               :block/title (:username creator) :block/name (:username creator)
               :block/tags #{:logseq.class/Page}
               :block/created-at now :block/updated-at now
               :logseq.property.user/name (:username creator)
               :logseq.property.user/email (:email creator)})))))

(defn- authored-write! [conn creator mutate & args]
  (if-not creator
    (apply mutate conn args)
    (let [result (volatile! nil)
          metadata (volatile! nil)
          before @conn]
      ;; Keep identity scoped to synchronous work on an isolated connection.
      ;; The author and operation reach storage in the same transaction.
      (ldb/batch-transact-with-temp-conn!
       conn nil
       (fn [tx-conn tx-data]
         (vreset! result (apply mutate tx-conn args))
         (when-let [authorship (seq (created-by-tx before @tx-conn @tx-data creator))]
           (ldb/transact! tx-conn authorship)))
       :listen-db (fn [report]
                    (when (:outliner-op (:tx-meta report))
                      (vreset! metadata (:tx-meta report))))
       :transform-tx-meta (fn [_] @metadata))
      @result)))

(defn- deletion-ids
  [db entity page-delete?]
  (if page-delete?
    (let [page-block-ids (map :db/id (:block/_page entity))]
      (if (outliner-page/today-journal-page? entity)
        (set page-block-ids)
        (into #{(:db/id entity)}
              (concat page-block-ids (ldb/get-block-full-children-ids db (:db/id entity))))))
    ;; Use the outliner plan because deleting blocks can also retract comment threads.
    (into #{}
          (keep (fn [tx]
                  (when (and (vector? tx) (= :db/retractEntity (first tx)))
                    (second tx))))
          (:tx-data (outliner-core/delete-blocks db [entity] {})))))

(defn- externally-referenced-deletion?
  [db entity page-delete?]
  (let [ids (deletion-ids db entity page-delete?)]
    (some (fn [id]
            (some #(not (contains? ids (:e %)))
                  (d/datoms db :avet :block/refs id)))
          ids)))

(defn- delete-response!
  [{:keys [^js self conn e2ee? handler]} entity page-delete?]
  ;; The server can see indexed references but cannot inspect their encrypted source text.
  (if (and e2ee? (externally-referenced-deletion? @conn entity page-delete?))
    (http/error-response "cannot delete a referenced entity from an E2EE graph" 409)
    (let [opts {:skip-ref-title-rewrite? e2ee?}
          deleted? (if page-delete?
                     (apply outliner-page/delete! conn (:block/uuid entity) (when e2ee? [opts]))
                     (outliner-core/delete-blocks! conn [entity] opts))]
      (if (and (= :semantic/properties-delete handler) (not deleted?))
        (http/bad-request "property cannot be deleted")
        (do
          (broadcast-change! self)
          (js/Response. nil #js {:status 204}))))))

(defn- handle-pages [{:keys [^js self request ^js url conn db handler path-params e2ee? creator] :as context}]
  (case handler
    :semantic/pages-list
    (paginated-response url :blocks (list-pages db) block-response)

    :semantic/pages-create
    (p/let [body (body-clj request)]
      (if-not (non-blank-string? (:title body))
        (http/bad-request "missing title")
        (let [[title page-id] (authored-write! conn creator outliner-page/create! (:title body)
                                                     {:encrypted-title? e2ee? :encrypted-name (:name body)})]
          (broadcast-change! self)
          (http/json-response nil {:uuid (str page-id) :kind "page" :title title} 201))))

    :semantic/pages-blocks
    (if-let [page (find-visible-entity db (:page-id path-params))]
      (if-not (page? page)
        (http/bad-request "block is not a page")
        (paginated-page-blocks-response db page url))
      (http/not-found))

    :semantic/pages-references
    (if-let [page (find-visible-entity db (:page-id path-params))]
      (if (page? page)
        (indexed-reference-response db url :references :block/refs (:db/id page))
        (http/not-found))
      (http/not-found))

    :semantic/pages-get
    (if-let [page (find-visible-entity db (:page-id path-params))]
      (if (page? page) (http/json-response nil (block-response page)) (http/not-found))
      (http/not-found))

    :semantic/pages-update
    (p/let [body (body-clj request)
            page (find-entity db (:page-id path-params))]
      (if (or (not (page? page)) (not (non-blank-string? (:title body))))
        (http/bad-request "invalid page-id or title")
        (do
          (authored-write! conn creator outliner-core/save-block! {:block/uuid (:block/uuid page) :block/title (:title body)}
                                     :encrypted-title? e2ee? :encrypted-name (:name body))
          (broadcast-change! self)
          (http/json-response nil (assoc (block-response page) :title (:title body))))))

    :semantic/pages-delete
    (if-let [page (find-entity db (:page-id path-params))]
      (if-not (page? page)
        (http/bad-request "block is not a page")
        (delete-response! context page true))
      (http/not-found))))

(defn- handle-blocks [{:keys [^js self request conn db handler path-params e2ee? creator] :as context}]
  (case handler

    :semantic/blocks-get
    (if-let [block (find-visible-entity db (:block-id path-params))]
      (http/json-response nil (block-response block))
      (http/not-found))

    :semantic/blocks-update
    (p/let [body (body-clj request)
            block (find-entity db (:block-id path-params))]
      (cond
        (or (nil? block) (not (non-blank-string? (:title body))))
        (http/bad-request "invalid block-id or title")
        (refs-error db e2ee? body)
        (http/bad-request (refs-error db e2ee? body))
        :else
        (do
          (authored-write! conn creator
                           (fn [actor-conn]
                             (outliner-core/save-block!
                              actor-conn
                              (assoc (prepare-block-title! actor-conn e2ee? (:title body)
                                                           (when-not e2ee? (:refs body)))
                                     :block/uuid (:block/uuid block))
                              :encrypted-title? e2ee? :encrypted-name (:name body))
                             (when (and e2ee? (contains? body :refs))
                               (replace-title-refs! actor-conn (:block/uuid block) (:refs body)))))
          (broadcast-change! self)
          (http/json-response nil {:uuid (str (:block/uuid block)) :kind (block-kind block) :title (:title body)}))))

    :semantic/blocks-delete
    (if-let [block (find-entity db (:block-id path-params))]
      (delete-response! context block (page? block))
      (http/not-found))

    :semantic/blocks-move
    (p/let [body (body-clj request)]
      ;; Resolve anchors and move synchronously against the graph after the body read.
      (let [current-db @conn
            blocks (mapv #(find-entity current-db %) (:block-ids body))
            target (find-entity current-db (:target-id body))
            moving-ids (set (map :db/id blocks))
            position (:position body)]
        (if-let [[anchor opts]
                 (when (and (seq blocks) target
                            (not (contains? moving-ids nil))
                            (= (count blocks) (count moving-ids))
                            (not (contains? moving-ids (:db/id target)))
                            (not (entity-util/some-parent target #(contains? moving-ids (:db/id %))))
                            (contains? #{"before" "after" "first-child" "last-child"} position))
                   (outliner-core/resolve-position current-db target position moving-ids))]
          (do
            (outliner-core/move-blocks! conn blocks anchor opts)
            (broadcast-change! self)
            (http/json-response nil {:uuids (mapv #(str (:block/uuid %)) blocks) :moved true}))
          (http/bad-request "invalid blocks, target, or position"))))

    :semantic/blocks-insert-children
    (p/let [body (body-clj request)
            target (find-entity db (:block-id path-params))]
      (cond
        (or (nil? target) (not (contains? #{"append" "prepend"} (:position body)))
            (not (valid-tree-identities? db target (:blocks body))))
        (http/bad-request "invalid target, position, or blocks")
        (nodes-refs-error db e2ee? (:blocks body))
        (http/bad-request (nodes-refs-error db e2ee? (:blocks body)))
        :else
        (let [inserted (authored-write! conn creator insert-tree! target (:blocks body) (:position body) e2ee?)]
          (broadcast-change! self)
          (http/json-response nil {:blocks inserted} 201))))

    :semantic/blocks-insert-tree
    (p/let [body (body-clj request)
            target (find-entity db (:target-id body))]
      (cond
        (or (nil? target) (not (valid-tree-identities? db target (:blocks body))))
        (http/bad-request "invalid target or blocks")
        (nodes-refs-error db e2ee? (:blocks body))
        (http/bad-request (nodes-refs-error db e2ee? (:blocks body)))
        :else
        (let [inserted (authored-write! conn creator insert-tree! target (:blocks body) (or (:position body) "append") e2ee?)]
          (broadcast-change! self)
          (http/json-response nil {:blocks inserted} 201))))))

(defn- handle-block-properties [{:keys [^js self request conn db handler path-params e2ee? creator]}]
  (case handler

    :semantic/blocks-set-property
    (p/let [body (body-clj request)
            block (find-entity db (:block-id path-params))
            property-ident (resolve-mutable-property-ident db (:property-id path-params) e2ee?)
            prepared (when property-ident (prepare-property-value db property-ident (:value body) e2ee?))]
      (cond
        (nil? block) (http/bad-request "block not found")
        (nil? property-ident) (http/bad-request "property not found")
        (not (contains? body :value)) (http/bad-request "missing property value")
        (:error prepared) (http/bad-request (:error prepared))
        :else
        (do (authored-write! conn creator set-prepared-property! (:db/id block) property-ident (:value prepared) true)
            (broadcast-change! self)
            (http/json-response nil {:updated true}))))

    :semantic/blocks-delete-property
    (let [block (find-entity db (:block-id path-params))
          property-ident (resolve-mutable-property-ident db (:property-id path-params) e2ee?)]
      (if (or (nil? block) (nil? property-ident))
        (http/bad-request "invalid block or property")
        (do
          (outliner-property/remove-block-property! conn (:db/id block) property-ident)
          (broadcast-change! self)
          (js/Response. nil #js {:status 204}))))

    :semantic/blocks-batch-set-property
    (p/let [body (body-clj request)
            entries (if (sequential? (:entries body)) (:entries body) [])
            resolved (mapv (fn [{:keys [block-id property-id value]}]
                             (let [property-ident (resolve-mutable-property-ident db property-id e2ee?)]
                               {:block (find-entity db block-id)
                                :property-ident property-ident
                                :prepared (when property-ident
                                            (prepare-property-value db property-ident value e2ee?))})) entries)]
      (if (or (not (seq entries))
              (some #(or (nil? (:block %)) (nil? (:property-ident %))
                         (:error (:prepared %))) resolved))
        (http/bad-request "invalid batch property entry")
        (do (authored-write! conn creator ldb/batch-transact-with-temp-conn! {:outliner-op :batch-set-property}
             (fn [temp-conn]
               (doseq [{:keys [block property-ident prepared]} resolved]
                 (set-prepared-property! temp-conn (:db/id block) property-ident (:value prepared)
                                         (true? (:isResetExistingValues body))))))
            (broadcast-change! self)
            (http/json-response nil {:updated (count resolved)}))))

    :semantic/blocks-batch-delete-property
    (p/let [body (body-clj request)
            entries (if (sequential? (:entries body)) (:entries body) [])
            resolved (mapv (fn [{:keys [block-id property-id]}]
                             {:block (find-entity db block-id)
                              :property-ident (resolve-mutable-property-ident db property-id e2ee?)}) entries)]
      (if (or (not (seq entries)) (some #(or (nil? (:block %)) (nil? (:property-ident %))) resolved))
        (http/bad-request "invalid batch property entry")
        (do
          (authored-write! conn creator ldb/batch-transact-with-temp-conn! {:outliner-op :batch-remove-property}
           (fn [temp-conn]
             (doseq [{:keys [block property-ident]} resolved]
               (outliner-property/remove-block-property! temp-conn (:db/id block) property-ident))))
          (broadcast-change! self)
          (http/json-response nil {:deleted (count resolved)}))))))

(defn- handle-capture-and-tags [{:keys [^js self request ^js url conn db handler path-params e2ee? creator] :as context}]
  (case handler

    :semantic/capture
    (p/let [body (body-clj request)]
      (cond
        (or (not (sequential? (:blocks body))) (empty? (:blocks body)))
        (http/bad-request "missing blocks")
        (nodes-refs-error db e2ee? (:blocks body))
        (http/bad-request (nodes-refs-error db e2ee? (:blocks body)))
        :else
        (let [today (authored-write! conn creator ensure-today-page!)]
          (if-not (valid-tree-identities? @conn today (:blocks body))
            (http/bad-request "invalid capture block identities")
            (let [inserted (authored-write! conn creator insert-tree! today (:blocks body) "append" e2ee?)]
              (broadcast-change! self)
              (http/json-response nil {:page-id (str (:block/uuid today)) :blocks inserted} 201))))))

    :semantic/tags-list
    (paginated-response url :tags (entities-by-avet db :block/tags :logseq.class/Tag) tag-response)

    :semantic/tags-create
    (p/let [body (body-clj request)]
      (if-not (non-blank-string? (:title body))
        (http/bad-request "missing title")
        (let [[title tag-id] (authored-write! conn creator outliner-page/create! (:title body)
                                                     {:class? true
                                                      :encrypted-title? e2ee? :encrypted-name (:name body)})]
          (broadcast-change! self)
          (http/json-response nil {:uuid (str tag-id) :title title} 201))))

    :semantic/tags-get
    (if-let [tag (find-visible-entity db (:tag-id path-params))]
      (if (tag? tag) (http/json-response nil (tag-response tag)) (http/not-found))
      (http/not-found))

    :semantic/tags-objects
    (if-let [tag (find-visible-entity db (:tag-id path-params))]
      (if (tag? tag)
        (indexed-reference-response db url :objects :block/tags (:db/id tag))
        (http/not-found))
      (http/not-found))

    :semantic/tags-update
    (p/let [body (body-clj request)
            tag (find-entity db (:tag-id path-params))]
      (if (or (not (tag? tag)) (not (non-blank-string? (:title body))))
        (http/bad-request "invalid tag-id or title")
        (do
          (authored-write! conn creator outliner-core/save-block! {:block/uuid (:block/uuid tag) :block/title (:title body)}
                                     :encrypted-title? e2ee? :encrypted-name (:name body))
          (broadcast-change! self)
          (http/json-response nil (assoc (tag-response tag) :title (:title body))))))

    :semantic/tags-delete
    (if-let [tag (find-entity db (:tag-id path-params))]
      (if-not (tag? tag)
        (http/not-found)
        (delete-response! context tag true))
      (http/not-found))))

(defn- handle-tasks [{:keys [^js self request ^js url conn db handler e2ee? creator]}]
  (case handler
    :semantic/tasks-list
    (let [status (.get (.-searchParams url) "status")
          priority (.get (.-searchParams url) "priority")
          content (some-> (.get (.-searchParams url) "content") string/lower-case)
          status-choice (when status (resolve-property-choice db :logseq.property/status
                                                              task-status-idents status))
          priority-choice (when priority (resolve-property-choice db :logseq.property/priority
                                                                  task-priority-idents priority))]
      (cond
        (and status (nil? status-choice)) (http/bad-request "invalid task status")
        (and priority (nil? priority-choice)) (http/bad-request "invalid task priority")
        :else
        (indexed-reference-response
         db url :tasks :block/tags :logseq.class/Task
         {:entity-filter
          (fn [entity]
            (and (or (nil? status-choice)
                     (= (:db/id status-choice) (:db/id (:logseq.property/status entity))))
                 (or (nil? priority-choice)
                     (= (:db/id priority-choice) (:db/id (:logseq.property/priority entity))))
                 (or (nil? content)
                     (string/includes? (string/lower-case (or (:block/title entity) "")) content))))
          :response-fn task-response})))

    :semantic/tasks-create
    (p/let [body (body-clj request)]
      (let [status (or (:status body) "todo")
            priority (:priority body)
            status-choice (resolve-property-choice db :logseq.property/status task-status-idents status)
            priority-choice (when priority
                              (resolve-property-choice db :logseq.property/priority
                                                       task-priority-idents priority))
            target (when-let [page-id (:page-id body)]
                     (find-entity db page-id))]
        (cond
          (not (non-blank-string? (:title body))) (http/bad-request "missing task title")
          (nil? status-choice) (http/bad-request "invalid task status")
          (and priority (nil? priority-choice)) (http/bad-request "invalid task priority")
          (and (:page-id body) (not (page? target))) (http/bad-request "invalid task page-id")
          (refs-error db e2ee? body) (http/bad-request (refs-error db e2ee? body))
          :else
          (let [task-id (atom nil)]
            (authored-write! conn creator ldb/batch-transact-with-temp-conn! {:outliner-op :create-task}
             (fn [temp-conn]
               (let [target (if target
                              (d/entity @temp-conn [:block/uuid (:block/uuid target)])
                              (ensure-today-page! temp-conn))
                     inserted (first (insert-tree! temp-conn target [{:title (:title body) :refs (:refs body)}] "append" e2ee?))
                     task-uuid (uuid (:uuid inserted))
                     task (d/entity @temp-conn [:block/uuid task-uuid])]
                 (reset! task-id task-uuid)
                 (outliner-property/set-block-property! temp-conn (:db/id task) :block/tags
                                                        (:db/id (d/entity @temp-conn :logseq.class/Task)))
                 (outliner-property/set-block-property! temp-conn (:db/id task) :logseq.property/status
                                                        (:db/id status-choice))
                 (when priority-choice
                   (outliner-property/set-block-property! temp-conn (:db/id task) :logseq.property/priority
                                                          (:db/id priority-choice)))
                 (doseq [property-ident [:logseq.property/scheduled :logseq.property/deadline]
                         :let [value (get body (keyword (name property-ident)))]
                         :when (some? value)]
                   (outliner-property/set-block-property! temp-conn (:db/id task) property-ident value)))))
            (broadcast-change! self)
            (http/json-response nil (task-response (d/entity @conn [:block/uuid @task-id])) 201)))))))

(defn- handle-assets
  [{:keys [^js self request ^js url conn db handler path-params e2ee? creator]}]
  (case handler
    :semantic/assets-list
    (paginated-response url :assets
                        (entities-by-avet db :logseq.property.asset/type)
                        asset-response)

    :semantic/assets-create
    (let [file-name (.get (.-searchParams url) "file-name")
          raw-size (.get (.-searchParams url) "size")
          size (when (and raw-size (re-matches #"\d+" raw-size))
                 (js/parseInt raw-size 10))
          checksum (some-> (.get (.-searchParams url) "checksum") string/lower-case)
          encoding (.get (.-searchParams url) "encoding")
          asset-type (when (string? file-name) (db-asset/asset-path->type file-name))
          page-id (.get (.-searchParams url) "page-id")
          target (when page-id (find-entity db page-id))
          ^js bucket (some-> (.-env self) (aget "LOGSEQ_SYNC_ASSETS"))]
      (cond
        (or (not (seq file-name)) (not (seq asset-type))) (http/bad-request "invalid asset file-name")
        (nil? size) (http/bad-request "invalid asset size")
        (> size assets-handler/max-asset-size) (http/error-response "asset too large" 413)
        (not (and (string? checksum) (re-matches #"[0-9a-f]{64}" checksum)))
        (http/bad-request "invalid asset checksum")
        (and encoding (not= "base64" encoding)) (http/bad-request "invalid asset encoding")
        (and page-id (not (page? target))) (http/bad-request "invalid asset page-id")
        (nil? bucket) (http/error-response "missing assets bucket" 500)
        (seq (d/datoms db :avet :logseq.property.asset/checksum checksum))
        (http/error-response "asset checksum already exists" 409)
        :else
        (let [asset-id (random-uuid)
              key (str (.get (.-searchParams url) "graph-id") "/" asset-id "." asset-type)
              title (or (.get (.-searchParams url) "title")
                        (db-asset/asset-name->title file-name))]
          (-> (p/let [upload-response (assets-handler/<put-stream!
                                       bucket key (.-body request)
                                       {:size size
                                        :content-type (.get (.-headers request) "content-type")
                                        :checksum checksum
                                        :asset-type asset-type
                                        :encoding encoding
                                        :e2ee? e2ee?})]
                (if-not (.-ok upload-response)
                  upload-response
                  (-> (p/let [target (or target (authored-write! conn creator ensure-today-page!))
                              block {:block/uuid asset-id
                                     :block/title title
                                     :block/tags #{:logseq.class/Asset}
                                     :logseq.property.asset/type asset-type
                                     :logseq.property.asset/size size
                                     :logseq.property.asset/checksum checksum
                                     :logseq.property.asset/remote-metadata {:checksum checksum
                                                                            :type asset-type}}
                              _ (authored-write! conn creator outliner-core/insert-blocks! [block] target
                                                              {:sibling? false :bottom? true
                                                               :keep-uuid? true})
                              asset (d/entity @conn [:block/uuid asset-id])]
                        (broadcast-change! self)
                        (http/json-response nil (asset-response asset) 201))
                      (p/catch (fn [error]
                                 (p/let [_ (.delete bucket key)]
                                   (throw error)))))))
              (p/catch (fn [error]
                         (http/error-response (or (.-message error) "asset upload failed") 500)))))))

    :semantic/assets-get
    (if-let [asset (find-visible-entity db (:asset-block-id path-params))]
      (if-not (asset? asset)
        (http/bad-request "block is not an asset")
        (p/let [link (asset-link/<temporary-url request (.-env self)
                                                (.get (.-searchParams url) "graph-id")
                                                (:block/uuid asset)
                                                (:logseq.property.asset/type asset))]
          (http/json-response nil (merge (asset-response asset) link))))
      (http/not-found))))

(defn- handle-properties-and-search
  [{:keys [^js self request ^js url conn db handler path-params e2ee? creator] :as context}]
  (case handler

    :semantic/properties-list
    (paginated-response url :properties (->> (db-db/get-all-properties db)
                                              (remove entity-util/hidden?))
                        property-response)

    :semantic/properties-create
    (p/let [body (body-clj request)]
      (if (or (not (non-blank-string? (:title body))) (not (valid-property-schema? body)))
        (http/bad-request "invalid property schema")
        (let [property (authored-write! conn creator outliner-property/upsert-property! nil
                        {:logseq.property/type (keyword (or (:type body) "default"))
                         :db/cardinality (keyword (or (:cardinality body) "db.cardinality/one"))}
                        {:property-name (:title body) :e2ee? e2ee? :encrypted-name (:name body)})]
          (broadcast-change! self)
          (http/json-response nil (property-response property) 201))))

    :semantic/properties-get
    (if-let [property (resolve-property db (:property-id path-params))]
      (if (property? property) (http/json-response nil (property-response property)) (http/not-found))
      (http/not-found))

    :semantic/properties-update
    (p/let [body (body-clj request)
            property (resolve-property db (:property-id path-params))]
      (if (or (not (property? property)) (empty? body) (not (valid-property-schema? body)))
        (http/bad-request "invalid property-id or update")
        (let [schema (cond-> {}
                       (:type body) (assoc :logseq.property/type (keyword (:type body)))
                       (:cardinality body) (assoc :db/cardinality (keyword (:cardinality body))))
              updated (authored-write! conn creator outliner-property/upsert-property! (:db/ident property) schema
                       (cond-> {:e2ee? e2ee? :encrypted-name (:name body)}
                         (:title body) (assoc :property-name (:title body))))]
          (broadcast-change! self)
          (http/json-response nil (property-response updated)))))

    :semantic/properties-delete
    (if-let [property (resolve-property db (:property-id path-params))]
      (if-not (property? property)
        (http/not-found)
        (delete-response! context property true))
      (http/not-found))

    :semantic/search
    (let [query (.get (.-searchParams url) "q")]
      (if-not (seq query)
        (http/bad-request "missing q")
        (paginated-response url :results
                            (search-results db query (.get (.-searchParams url) "types"))
                            search-result-response
                            paginate-bounded)))))

(def ^:private page-handlers
  #{:semantic/pages-list :semantic/pages-create :semantic/pages-blocks :semantic/pages-references :semantic/pages-get
    :semantic/pages-update :semantic/pages-delete})

(def ^:private block-handlers
  #{:semantic/blocks-get :semantic/blocks-update :semantic/blocks-delete :semantic/blocks-move
    :semantic/blocks-insert-children :semantic/blocks-insert-tree})

(def ^:private block-property-handlers
  #{:semantic/blocks-set-property :semantic/blocks-delete-property
    :semantic/blocks-batch-set-property :semantic/blocks-batch-delete-property})

(def ^:private capture-and-tag-handlers
  #{:semantic/capture :semantic/tags-list :semantic/tags-create :semantic/tags-get :semantic/tags-objects
    :semantic/tags-update :semantic/tags-delete})

(def ^:private task-handlers
  #{:semantic/tasks-list :semantic/tasks-create})

(def ^:private asset-handlers
  #{:semantic/assets-list :semantic/assets-create :semantic/assets-get})

(def ^:private property-and-search-handlers
  #{:semantic/properties-list :semantic/properties-create :semantic/properties-get
    :semantic/properties-update :semantic/properties-delete
    :semantic/search})

;; E2EE write validation: on encrypted graphs, every title field a caller
;; supplies must already be an encrypted package — plaintext returns 400.
(def ^:private e2ee-title-handlers
  #{:semantic/pages-create :semantic/pages-update :semantic/blocks-update
    :semantic/tags-create :semantic/tags-update :semantic/tasks-create
    :semantic/properties-create :semantic/properties-update})

(def ^:private e2ee-tree-handlers
  #{:semantic/blocks-insert-children :semantic/blocks-insert-tree :semantic/capture})

(def ^:private e2ee-gated-write-handlers
  (into e2ee-title-handlers (conj e2ee-tree-handlers :semantic/assets-create)))

(def ^:private e2ee-name-handlers
  #{:semantic/pages-create :semantic/pages-update :semantic/tags-create :semantic/tags-update
    :semantic/properties-create :semantic/properties-update})

(defn- block-trees-titles [nodes]
  (mapcat (fn [node] (cons (:title node) (block-trees-titles (:children node))))
          nodes))

(defn- <e2ee-write-titles
  "Titles a write operation wants to store. Assets: the title query param
  (required on e2ee — otherwise a plaintext name would be derived from
  file-name). Others: body titles from a request clone."
  [{:keys [request ^js url db path-params]} handler]
  (if (= handler :semantic/assets-create)
    (p/resolved [(.get (.-searchParams url) "title")])
    (p/let [body (body-clj (.clone request))]
      (vec (concat
            (when (and (contains? e2ee-title-handlers handler) (contains? body :title))
              [(:title body)])
            (when (and (contains? body :title)
                       (or (contains? e2ee-name-handlers handler)
                           (and (= handler :semantic/blocks-update)
                                (:block/name (find-entity db (:block-id path-params))))))
              [(:name body)])
            (when (contains? e2ee-tree-handlers handler)
              (block-trees-titles (:blocks body))))))))

(defn- <e2ee-write-response [context handler]
  (p/let [titles (<e2ee-write-titles context handler)]
    (if (every? e2ee-handler/encrypted-package? titles)
      ::allowed
      (http/bad-request "content must be an encrypted package on e2ee graphs"))))

(defn- dispatch-handle [context handler]
  (cond
    (contains? page-handlers handler) (handle-pages context)
    (contains? block-handlers handler) (handle-blocks context)
    (contains? block-property-handlers handler) (handle-block-properties context)
    (contains? capture-and-tag-handlers handler) (handle-capture-and-tags context)
    (contains? task-handlers handler) (handle-tasks context)
    (contains? asset-handlers handler) (handle-assets context)
    (contains? property-and-search-handlers handler) (handle-properties-and-search context)
    :else (http/not-found)))

(defn handle [{:keys [^js self route ^js url] :as context}]
  (let [conn (ensure-conn! self)
        handler (:handler route)
        db @conn
        ;; The index's graph_e2ee flag is authoritative and reaches the DO via
        ;; the graph-e2ee param; the in-graph kv is only set at RTC upload, so
        ;; check both — encrypted either way.
        e2ee? (or (ldb/get-graph-rtc-e2ee? db)
                  (= "true" (.get (.-searchParams url) "graph-e2ee")))
        context (assoc context :conn conn :db db :handler handler :e2ee? e2ee?
                       :path-params (:path-params route)
                       :creator (request-creator (:request context) e2ee?))]
    (if (and e2ee? (contains? e2ee-gated-write-handlers handler))
      (p/let [result (<e2ee-write-response context handler)]
        (if (= ::allowed result)
          (dispatch-handle context handler)
          result))
      (dispatch-handle context handler))))
