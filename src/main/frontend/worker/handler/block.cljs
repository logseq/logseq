(ns frontend.worker.handler.block
  "Block loading, hierarchy, and reference operations."
  (:require
   [clojure.string :as string]
   [datascript.core :as d]
   [frontend.common.thread-api :refer [def-thread-api]]
   [frontend.worker.handler.block-breadcrumb :as block-breadcrumb]
   [frontend.worker.handler.comments :as comments-handler]
   [frontend.worker.handler.property :as property-handler]
   [frontend.worker.handler.query :as query-handler]
   [frontend.worker.handler.search :as search-handler]
   [frontend.worker.plain-value :as worker-plain]
   [frontend.worker.state :as worker-state]
   [frontend.worker.sync.client-op :as client-op]
   [logseq.common.util :as common-util]
   [logseq.common.util.date-time :as date-time-util]
   [logseq.db :as ldb]
   [logseq.db.common.initial-data :as common-initial-data]
   [logseq.db.common.reference :as db-reference]))

(defn- resolve-block-entity
  [db id-or-page-name]
  (let [eid (cond
              (uuid? id-or-page-name)
              [:block/uuid id-or-page-name]

              (integer? id-or-page-name)
              id-or-page-name

              (keyword? id-or-page-name)
              id-or-page-name

              :else
              nil)]
    (cond
      eid
      (d/entity db eid)

      (string? id-or-page-name)
      (if (common-util/uuid-string? id-or-page-name)
        (d/entity db [:block/uuid (uuid id-or-page-name)])
        (d/entity db (common-initial-data/get-first-page-by-name db (name id-or-page-name))))

      :else
      nil)))

(def ^:private canonical-block-excluded-attrs
  #{:block/children
    :block/properties
    :block/properties-text-values
    ;; Legacy many-ref; migrate deletes this attr. 4k-movies still stores
    ;; a copy of :block/refs here and expanding it doubled snapshot work.
    :block/path-refs})

(defn- valid-revision?
  [value]
  (and (integer? value) (not (neg? value))))

(defn- fail-render-read!
  [message data]
  (throw (ex-info message data)))

(defn- render-basis-rev
  [db]
  (let [basis-rev (:max-tx db)]
    (when-not (valid-revision? basis-rev)
      (fail-render-read! "Invalid renderer basis revision"
                         {:basis-rev basis-rev}))
    basis-rev))

(def ^:dynamic *attr-schema-cache* nil)

(defn- render-attr-schema
  [db attr]
  (let [cache *attr-schema-cache*]
    (if (and cache (contains? @cache attr))
      (get @cache attr)
      (let [schema (or (get (d/schema db) attr)
                       (when-let [attr-entity (d/entity db attr)]
                         (select-keys attr-entity [:db/valueType :db/cardinality])))]
        (when cache
          (vswap! cache assoc attr schema))
        schema))))

(defn- canonical-attr?
  [attr]
  (and (not (contains? canonical-block-excluded-attrs attr))
       (not= "block.temp" (namespace attr))))

(defn- eavt-scalar
  [db eid attr]
  (when-let [datom (first (d/datoms db :eavt eid attr))]
    (:v datom)))

(defn- hidden-membership-child?
  "Property-value and closed-value blocks are parented to their owner but are
   not outline children. Same filter as :block/_parent and membership-row."
  [db child-id]
  (or (some? (eavt-scalar db child-id :logseq.property/created-from-property))
      (some? (eavt-scalar db child-id :block/closed-value-property))))

(defn- block-has-children?
  [db block-id]
  (boolean
   (some (fn [{:keys [e]}]
           (not (hidden-membership-child? db e)))
         (d/datoms db :avet :block/parent block-id))))

(defn- block-has-property-value-children?
  "Parented property-value / closed-value blocks. Outline-only has-children?
   ignores these, but Backspace merge still needs them so it does not drop
   Text/URL/query values when joining across a parent boundary."
  [db block-id]
  (boolean
   (some (fn [{:keys [e]}]
           (hidden-membership-child? db e))
         (d/datoms db :avet :block/parent block-id))))

(defn- block-revision
  [db eid]
  (let [revision (eavt-scalar db eid :block/tx-id)]
    (if (nil? revision) 0 revision)))

(defn- tagged-with-ident?
  [db eid tag-ident]
  (some (fn [datom]
          (= tag-ident (eavt-scalar db (:v datom) :db/ident)))
        (d/datoms db :eavt eid :block/tags)))

(defn- property-entity?
  [db eid]
  (tagged-with-ident? db eid :logseq.class/Property))

(defn- class-entity?
  [db eid]
  (tagged-with-ident? db eid :logseq.class/Tag))

(defn- block-order-list-type
  [db eid]
  (when-let [value (eavt-scalar db eid :logseq.property/order-list-type)]
    (let [label (if (integer? value)
                  (eavt-scalar db value :block/title)
                  (str value))]
      (some-> label string/lower-case))))

(defn- inline-ref-attr?
  "Table cells need property/tag/parent refs. :block/refs is only required
  to resolve [[id]] titles; a Movie row's 37 refs are the same pages already
  inlined on actors/genre plus path-refs."
  [attr replace-id-refs?]
  (or (not= attr :block/refs)
      replace-id-refs?))

(declare block-refs-count block-positioned-properties-map)

(defn- journal-title-format
  [db]
  (or (when-let [journal-class-id (d/entid db :logseq.class/Journal)]
        (eavt-scalar db journal-class-id :logseq.property.journal/title-format))
      date-time-util/default-journal-title-formatter))

(defn- computed-journal-title
  "Journal headings follow the current title-format even when the stored datom is stale."
  [db entity-id]
  (when-let [journal-day (and (tagged-with-ident? db entity-id :logseq.class/Journal)
                              (eavt-scalar db entity-id :block/journal-day))]
    (date-time-util/int->journal-title journal-day (journal-title-format db))))

(defn renderer-display-title
  "Return the renderer-facing block title with id refs resolved."
  [db entity-id]
  (or (computed-journal-title db entity-id)
      (let [stored-title (eavt-scalar db entity-id :block/title)]
        (cond
          (and (string? stored-title)
               (string/includes? stored-title "[["))
          (:block/title (d/entity db entity-id))

          (string? stored-title)
          stored-title

          :else
          nil))))

(defn renderer-raw-title
  [db entity-id]
  (or (computed-journal-title db entity-id)
      (let [stored-title (eavt-scalar db entity-id :block/title)]
        (cond
          (and (string? stored-title)
               (string/includes? stored-title "[["))
          (:block/raw-title (d/entity db entity-id))

          (string? stored-title)
          stored-title

          :else
          nil))))

(defn canonical-block
  [db entity]
  (let [entity-id (:db/id entity)
        block-uuid (or (:block/uuid entity)
                       (eavt-scalar db entity-id :block/uuid))
        block-tx-id (block-revision db entity-id)
        stored-title (eavt-scalar db entity-id :block/title)
        ;; Entity :block/title walks every :block/refs target to replace
        ;; id-refs. Table rows (All Pages / Movies / journals) have plain
        ;; titles; doing that for a screen-sized snapshot is multi-second work.
        replace-id-refs? (and (string? stored-title)
                              (string/includes? stored-title "[["))
        raw-title (renderer-raw-title db entity-id)
        display-title (renderer-display-title db entity-id)
        order-list-type (block-order-list-type db entity-id)]
    (when-not (integer? entity-id)
      (fail-render-read! "Invalid canonical block entity"
                         {:db-id entity-id}))
    (when-not (uuid? block-uuid)
      (fail-render-read! "Invalid canonical block UUID"
                         {:db-id entity-id :block-uuid block-uuid}))
    (when-not (valid-revision? block-tx-id)
      (fail-render-read! "Invalid canonical block transaction ID"
                         {:db-id entity-id
                          :block-uuid block-uuid
                          :block-title display-title
                          :block-tx-id block-tx-id}))
    (let [block
          (reduce
           (fn [result {:keys [a v]}]
             (if (and (canonical-attr? a)
                      (inline-ref-attr? a replace-id-refs?))
               (let [{value-type :db/valueType
                      cardinality :db/cardinality} (render-attr-schema db a)
                     value (if (= :db.type/ref value-type)
                             (block-breadcrumb/shallow-ref-identity db v a)
                             v)]
                 (if (= :db.cardinality/many cardinality)
                   (update result a (fnil conj []) value)
                   (assoc result a value)))
               result))
           {:db/id entity-id}
           (d/datoms db :eavt entity-id))]
      (cond-> (assoc block
                     :block/tx-id block-tx-id
                     :block.temp/refs-count
                     (block-refs-count db entity-id)
                     :block.temp/has-children?
                     (block-has-children? db entity-id)
                     :block.temp/class-property-idents
                     (property-handler/block-class-property-idents db {:db/id entity-id})
                     :block.temp/positioned-properties
                     (block-positioned-properties-map db {:db/id entity-id}))
        (and (:logseq.property/view-for block)
             (not (contains? block :logseq.property.view/sort-groups-desc?)))
        (assoc :logseq.property.view/sort-groups-desc? true)

        (property-entity? db entity-id)
        (assoc :property/closed-values
               (:property/closed-values
                (property-handler/display-property-map db entity-id)))
        (string? raw-title)
        (assoc :block/raw-title raw-title)

        (string? display-title)
        (assoc :block/title display-title)

        order-list-type
        (assoc :block.temp/order-list-index
               (worker-plain/order-list-index (d/entity db entity-id) order-list-type))))))

(defn canonical-blocks
  [db block-uuids]
  (doseq [block-uuid block-uuids]
    (when-not (uuid? block-uuid)
      (fail-render-read! "Invalid canonical block UUID"
                         {:block-uuid block-uuid})))
  (binding [block-breadcrumb/*ref-identity-cache* (volatile! {})
            *attr-schema-cache* (volatile! {})
            property-handler/*display-property-cache* (volatile! {})
            property-handler/*block-class-properties-cache* (volatile! {})
            property-handler/*positioned-property-meta-cache* (volatile! {})]
    (let [requested
          (keep (fn [block-uuid]
                  (when-let [eid (:e (first (d/datoms db :avet :block/uuid block-uuid)))]
                    {:db/id eid :block/uuid block-uuid}))
                block-uuids)
        ;; Only requested rows become canonical snapshots. Positioned definitions
        ;; are shared within this batch; references remain shallow identities.
        ;; Expanding references into sibling snapshots made table windows slow.
        ;; Do not d/entity here: entity-plus ILookup on a Movie walks title/refs.
        groups (into {}
                     (map (fn [{:keys [block/uuid]}]
                            [uuid #{uuid}]))
                     requested)]
    {:basis-rev (render-basis-rev db)
     :groups groups
     :blocks
     (into {}
           (map (fn [row]
                  (let [block (canonical-block db row)]
                    [(:block/uuid block) block])))
           requested)})))

(def ^:private membership-row-attrs
  #{:block/uuid :block/order :block/collapsed?
    :block/closed-value-property
    :logseq.property/created-from-property
    :logseq.property/deleted-at})

(defn- membership-row-attr-map
  "One :eavt slice read covering every attribute needed to decide whether a
   child is part of a parent's membership and whether its subtree expands."
  [db child-id]
  (into {}
        (comp (filter #(contains? membership-row-attrs (:a %)))
              (map (fn [{:keys [a v]}] [a v])))
        (d/datoms db :eavt child-id)))

(defn- recycled-chain?
  "Whether the entity or any ancestor is marked deleted. Walks :block/parent
   through eavt slices instead of entities so membership checks stay cheap."
  [db entity-id]
  (loop [eid entity-id
         seen #{}]
    (cond
      (nil? eid) false
      (contains? seen eid) false
      (some? (eavt-scalar db eid :logseq.property/deleted-at)) true
      :else (recur (eavt-scalar db eid :block/parent) (conj seen eid)))))

(defn- membership-row
  [db parent-uuid parent-recycled? {:keys [e]}]
  (let [attrs (membership-row-attr-map db e)]
    (when-not (or parent-recycled?
                  (contains? attrs :logseq.property/deleted-at)
                  (contains? attrs :block/closed-value-property)
                  (contains? attrs :logseq.property/created-from-property))
      (let [child-uuid (:block/uuid attrs)
            order (:block/order attrs)]
        (when-not (uuid? child-uuid)
          (fail-render-read! "Invalid direct-child UUID"
                             {:parent-uuid parent-uuid
                              :block-uuid child-uuid}))
        ;; :block/order is {:optional true} for pages in normal-page, so a
        ;; parented page may legitimately have none. Sort those first,
        ;; matching ldb/sort-by-order, rather than failing the whole
        ;; membership read.
        (when-not (or (nil? order) (string? order))
          (fail-render-read! "Invalid direct-child order"
                             {:parent-uuid parent-uuid
                              :block-uuid child-uuid
                              :block-order order}))
        {:db/id e
         :block/uuid child-uuid
         :block/order order
         :block/collapsed? (true? (:block/collapsed? attrs))}))))

(defn- resolve-parent-id
  [db parent-uuid]
  (let [parent-id (:e (first (d/datoms db :avet :block/uuid parent-uuid)))]
    (when-not parent-id
      (fail-render-read! "Missing direct-children parent"
                         {:parent-uuid parent-uuid}))
    parent-id))

(defn- parent-membership
  [db parent-uuid parent-id parent-recycled?]
  (let [parent-tx-id (block-revision db parent-id)]
    (when-not (valid-revision? parent-tx-id)
      (fail-render-read! "Invalid direct-children parent transaction ID"
                         {:parent-uuid parent-uuid
                          :block-tx-id parent-tx-id}))
    {:parent-tx-id parent-tx-id
     :rows (->> (d/datoms db :avet :block/parent parent-id)
                (keep #(membership-row db parent-uuid parent-recycled? %))
                (sort-by :block/order)
                vec)}))

(defn direct-children-membership
  [db parent-uuid]
  (when-not (uuid? parent-uuid)
    (fail-render-read! "Invalid direct-children parent UUID"
                       {:parent-uuid parent-uuid}))
  (let [parent-id (resolve-parent-id db parent-uuid)
        {:keys [parent-tx-id rows]}
        (parent-membership db parent-uuid parent-id
                           (recycled-chain? db parent-id))]
    {:basis-rev (render-basis-rev db)
     :parent-tx-id parent-tx-id
     :items (mapv (juxt :block/uuid :block/order) rows)}))

(defn open-children-tree
  "Membership for expanded nodes of the subtree, visited in document order (a
   node's children come before its following siblings) and bounded to at most
   `node-limit` expanded nodes. Nodes beyond the limit produce no [:children]
   slot; the renderer loads them on demand when their rows mount."
  ([db root-uuid]
   (open-children-tree db root-uuid nil))
  ([db root-uuid node-limit]
   (when-not (uuid? root-uuid)
     (fail-render-read! "Invalid direct-children parent UUID"
                        {:parent-uuid root-uuid}))
   (let [root-id (resolve-parent-id db root-uuid)
         remaining0 (or node-limit ##Inf)]
     (loop [pending [[root-id root-uuid (recycled-chain? db root-id)]]
            seen #{}
            remaining remaining0
            children {}]
       (if-let [[parent-id parent-uuid parent-recycled?] (when (pos? remaining)
                                                           (peek pending))]
         (let [pending (pop pending)]
           (if (contains? seen parent-uuid)
             (recur pending seen remaining children)
             (let [{:keys [parent-tx-id rows]}
                   (parent-membership db parent-uuid parent-id parent-recycled?)
                   ;; Rows enqueued here passed every membership filter, so their
                   ;; ancestry is already known to be recycled-free. Reverse so
                   ;; the stack pops the first child first (document order).
                   open-children
                   (into [] (comp (remove :block/collapsed?)
                                  (map (fn [row] [(:db/id row) (:block/uuid row) false])))
                         (rseq rows))]
               (recur (into pending open-children)
                      (conj seen parent-uuid)
                      (dec remaining)
                      (assoc children parent-uuid
                             {:parent-tx-id parent-tx-id
                              :items (mapv (juxt :block/uuid :block/order) rows)})))))
         children)))))

(defn document-order-uuids
  "First `limit` uuids in render order: a node's expanded children come before
   its following siblings."
  [children root-uuid limit]
  (loop [pending (list root-uuid)
         n limit
         result []]
    (if (and (pos? n) (seq pending))
      (let [uuid (first pending)
            items (mapv first (:items (get children uuid)))]
        (recur (concat items (rest pending))
               (dec n)
               (conj result uuid)))
      result)))

(defn open-block-tree
  [db root-uuid]
  (let [children (open-children-tree db root-uuid)
        block-uuids (into #{root-uuid}
                          (mapcat (fn [{:keys [items]}] (map first items)))
                          (vals children))
        blocks (:blocks (canonical-blocks db (vec block-uuids)))
        root-membership (get children root-uuid)]
    (assoc root-membership
           :blocks (select-keys blocks block-uuids)
           :children children)))

(def ^:private block-children-limit 100)

(def ^:private block-refs-count-scan-limit 500)

(defn- direct-child-blocks
  ([db block-id]
   (direct-child-blocks db block-id false false))
  ([db block-id reverse?]
   (direct-child-blocks db block-id reverse? false))
  ([db block-id reverse? include-property-block?]
   (let [blocks (cond->> (d/datoms db :avet :block/parent block-id)
                  true (keep #(d/entity db (:e %)))
                  true ldb/sort-by-order
                  reverse? reverse)]
     (cond->> blocks
       (not include-property-block?)
       (remove :logseq.property/created-from-property)
       true
       (remove :block/closed-value-property)))))

(defn- get-block-children
  [db block {:keys [all? include-collapsed-children? include-property-block?]}]
  (let [[large-page? children-blocks]
        (loop [pending [block]
               seen #{(:db/id block)}
               result []]
          (if (and (not all?) (>= (count result) block-children-limit))
            [true result]
            (if-let [parent (peek pending)]
              (let [pending (pop pending)
                    expand? (or include-collapsed-children?
                                (not (true? (property-handler/entity-direct-value db parent :block/collapsed?)))
                                (some? (property-handler/entity-direct-value db parent :block/name)))
                    children (if expand?
                               (remove #(contains? seen (:db/id %))
                                       (direct-child-blocks db (:db/id parent) false include-property-block?))
                               [])]
                (recur (into pending children)
                       (into seen (map :db/id) children)
                       (into result children)))
              [false result])))
        children-blocks (remove ldb/recycled? children-blocks)
        children (if large-page?
                   (remove ldb/recycled? (direct-child-blocks db (:db/id block) false include-property-block?))
                   children-blocks)]
    {:large-page? large-page?
     :children children}))

(defn- plain-render-block?
  [db block]
  (empty? (remove #{:block/tags}
                  (property-handler/block-property-keys db block))))

(defn- block-positioned-properties-map
  [db block]
  (into {}
        (map (fn [[position idents]]
               [position (mapv #(property-handler/display-property-map db %) idents)]))
        (property-handler/block-positioned-property-idents-by-position db (:db/id block))))

(defn block-reactions
  [db block-id]
  (mapv #(d/pull db
                 '[:db/id :block/uuid :logseq.property.reaction/emoji-id
                   {:logseq.property/created-by-ref [:db/id :block/uuid :block/title]}]
                 (:e %))
        (d/datoms db :avet :logseq.property.reaction/target block-id)))

(def ^:private empty-render-display-properties
  {:full-properties []
   :hidden-properties []
   :description-property nil
   :class-properties-property nil})

(defn- assoc-base-render-data
  [db block block-map]
  (cond-> (assoc block-map
                 :block.temp/reactions (block-reactions db (:db/id block)))
    (plain-render-block? db block)
    (assoc :block.temp/positioned-properties {}
           :block.temp/display-properties empty-render-display-properties)))

(defn- block-refs-count
  [db block-id]
  (cond
    ;; Property pages are referenced by every node that uses them.
    ;; Walking that set for 18 Movie column headers was ~3.5s.
    (property-entity? db block-id)
    0

    ;; Class/tag pages hide their objects from refs-count. Walking
    ;; Movie's 3883 :block/refs to return 0 blocked the first Tags window.
    (class-entity? db block-id)
    0

    (and (empty? (d/datoms db :avet :block/refs block-id))
         (empty? (d/datoms db :eavt block-id :block/alias))
         (empty? (d/datoms db :avet :block/alias block-id)))
    0

    :else
    ;; Beyond the limit the exact count is deferred: the renderer fetches it
    ;; through the on-demand [:block-ref-count uuid] resource when the value
    ;; is actually displayed, instead of stalling block snapshots on a scan
    ;; proportional to a heavily referenced page's inbound refs.
    (common-initial-data/get-block-refs-count db block-id block-refs-count-scan-limit)))

(defn- assoc-render-property-data
  [db block block-map]
  (let [plain? (plain-render-block? db block)]
    (assoc block-map
           :block.temp/positioned-properties
           (if plain?
             {}
             (block-positioned-properties-map db block))
           :block.temp/display-properties
           (if plain?
             empty-render-display-properties
             (property-handler/display-properties db block {} false))
           :block.temp/reactions
           (block-reactions db (:db/id block)))))

(defn- assoc-root-render-data
  [db block block-map]
  (assoc (assoc-render-property-data db block block-map)
         :block.temp/page-display-properties
         (property-handler/display-properties db block {:page-title? true} false)
         :block.temp/bidirectional-properties
         (vec (ldb/get-bidirectional-properties db (:db/id block)))))

(defn get-block-and-children
  [db id-or-page-name {:keys [all? children? properties render-data? root-render-data?
                              include-collapsed-children? include-property-block?]
                       :or {include-collapsed-children? false}}]
  (when-let [block (resolve-block-entity db id-or-page-name)]
    (let [block-refs-count? (some #{:block.temp/refs-count} properties)
          children (when children?
                     (if include-property-block?
                       (->> (ldb/get-block-and-children
                             db (:block/uuid block) {:include-property-block? true})
                            next
                            (remove #(or (ldb/recycled? %)
                                         (:block/closed-value-property %))))
                       (:children
                        (get-block-children
                         db block {:all? all?
                                   :include-collapsed-children? include-collapsed-children?
                                   :include-property-block? include-property-block?}))))
          children' (when children?
                      (map (fn [child]
                             (let [child-map-base
                                   (worker-plain/entity-forward-map
                                    db child {:include-derived? (not include-property-block?)})
                                   child-map (cond
                                               render-data?
                                               (assoc-render-property-data db child child-map-base)

                                               (false? render-data?)
                                               (assoc-base-render-data db child child-map-base)

                                               :else
                                               child-map-base)]
                               (cond-> child-map
                                 (not include-property-block?)
                                 (assoc :block.temp/property-keys
                                        (property-handler/block-property-keys db child)
                                        :block.temp/has-children?
                                        (block-has-children? db (:db/id child))))))
                           children))
          block-map-base (-> (cond-> (merge
                                      (property-handler/entity-direct-map db block [:db/id :db/ident :block/uuid :block/name :block/tags])
                                      (worker-plain/entity-forward-map
                                       db block {:properties properties
                                                 :include-derived? (not include-property-block?)}))
                               (and (not include-property-block?)
                                    (or render-data? (empty? properties)))
                               (assoc :block/properties
                                      (property-handler/display-properties-for-block db block)))
                             (cond-> (not include-property-block?)
                               (assoc :block.temp/property-keys
                                      (property-handler/block-property-keys db block))))
          block-map (cond
                      root-render-data?
                      (assoc-root-render-data db block block-map-base)

                      render-data?
                      (assoc-render-property-data db block block-map-base)

                      (false? render-data?)
                      (assoc-base-render-data db block block-map-base)

                      :else
                      block-map-base)
          block' (cond-> (assoc block-map
                                :block/tags (or (:block/tags block-map) [])
                                :block/collapsed? (boolean (:block/collapsed? block-map)))

                   block-refs-count?
                   (assoc :block.temp/refs-count (common-initial-data/get-block-refs-count db (:db/id block)))
                   (not include-property-block?)
                   (assoc :block.temp/has-children?
                          (block-has-children? db (:db/id block))
                          :block.temp/has-property-value-children?
                          (block-has-property-value-children? db (:db/id block))))]
      (cond-> {:block block'}
        children?
        (assoc :children children')))))

(defn- sanitize-block-result
  [result]
  (cond-> result
    (:block result)
    (update :block common-util/remove-nils-non-nested)

    (:children result)
    (update :children common-util/fast-remove-nils)))

(defn- result-blocks
  [{:keys [block children]}]
  (cond-> (vec children)
    block (conj block)))

(defn- assoc-block-metadata
  [db conflicts-by-block commented-block-uuids now-ms render-data? block]
  (let [block-id (:db/id block)
        block-uuid (:block/uuid block)]
    (cond-> (assoc block
                   :block.temp/refs-count (block-refs-count db block-id)
                   :block.temp/comment-thread-present?
                   (contains? commented-block-uuids (str block-uuid))
                   :block.temp/sync-conflicts
                   (vec (get conflicts-by-block block-uuid)))
      render-data?
      (assoc :block.temp/task-spent-time
             (or (query-handler/task-spent-time db block-id now-ms) [])))))

(defn- assoc-result-block-metadata
  [result db conflicts-by-block commented-block-uuids now-ms render-data? root-render-data?]
  (cond-> result
    (:block result)
    (update :block #(assoc-block-metadata db conflicts-by-block commented-block-uuids
                                          now-ms (or render-data? root-render-data?) %))

    (:children result)
    (update :children (fn [children]
                        (mapv #(assoc-block-metadata db conflicts-by-block commented-block-uuids
                                                     now-ms render-data? %)
                              children)))))

(defn- get-blocks-response
  [repo requests]
  (when-let [db (some-> (worker-state/get-datascript-conn repo) deref)]
    (let [results (mapv (fn [{:keys [id opts]}]
                          (let [id' (if (and (string? id) (common-util/uuid-string? id)) (uuid id) id)]
                            (assoc (get-block-and-children db id' opts) :id id)))
                        requests)
          metadata-blocks (->> (map vector requests results)
                               (keep (fn [[request result]]
                                       (when (get-in request [:opts :block-metadata?])
                                         (result-blocks result))))
                               (mapcat identity))
          commented-block-uuids (when (seq metadata-blocks)
                                  (->> metadata-blocks
                                       (mapv :block/uuid)
                                       (comments-handler/get-comment-thread-block-uuids db)
                                       set))
          conflicts-by-block (when (seq metadata-blocks)
                               (client-op/get-all-sync-conflicts repo))
          now-ms (common-util/time-ms)]
      (->> (mapv (fn [request result]
                   (cond-> result
                     (get-in request [:opts :block-metadata?])
                     (assoc-result-block-metadata
                      db conflicts-by-block commented-block-uuids now-ms
                      (true? (get-in request [:opts :render-data?]))
                      (true? (get-in request [:opts :root-render-data?])))))
                 requests
                 results)
           (mapv #(-> %
                      sanitize-block-result
                      worker-plain/with-explicit-ref-fields-recursive))))))

(def-thread-api :thread-api/get-blocks
  [repo requests]
  (get-blocks-response repo requests))

(def-thread-api :thread-api/get-block-refs
  [repo id]
  (when-let [conn (worker-state/get-datascript-conn repo)]
    (->> (db-reference/get-linked-references @conn id)
         :ref-blocks
         (keep (fn [block]
                 (some-> (worker-plain/entity-forward-map @conn block {})
                         worker-plain/with-explicit-ref-fields-recursive))))))

(def-thread-api :thread-api/get-block-source
  [repo id]
  (when-let [conn (worker-state/get-datascript-conn repo)]
    (:db/id (first (:block/_alias (d/entity @conn id))))))

(defn unlinked-reference-exists?
  [db repo id]
  (let [block (d/entity db id)
        title (string/lower-case (:block/title block))
        page-ids (ldb/page-alias-set db id)
        result (search-handler/search-blocks repo title {:limit 100})]
    (boolean (some (fn [candidate]
                     (let [candidate (d/entity db (:db/id candidate))]
                       (and (not (contains? page-ids (:db/id candidate)))
                            (not (contains? page-ids (:db/id (:block/page candidate))))
                            (not ((set (map :db/id (:block/refs candidate))) id))
                            (string/includes? (string/lower-case (:block/title candidate)) title))))
                   result))))

(def-thread-api :thread-api/get-block-parents
  [repo id depth]
  (when-let [conn (worker-state/get-datascript-conn repo)]
    (let [block-id (:block/uuid (d/entity @conn id))]
      (->> (ldb/get-block-parents @conn block-id {:depth (or depth 3)})
           (map (fn [block]
                  (-> (into {} block)
                      (assoc :db/id (:db/id block)
                             :block/title (:block/title block)))))))))
