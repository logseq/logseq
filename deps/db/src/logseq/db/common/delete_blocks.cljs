(ns logseq.db.common.delete-blocks
  "Provides fn to handle any deletion to occur per ldb/transact!"
  (:require [clojure.string :as string]
            [datascript.core :as d]
            [logseq.common.util :as common-util]
            [logseq.common.util.block-ref :as block-ref]
            [logseq.common.util.page-ref :as page-ref]
            [logseq.db.common.entity-plus :as entity-plus]
            [logseq.db.frontend.content :as db-content]
            [logseq.db.frontend.entity-util :as entity-util]))

(defn- stored-title
  "UUID-form title. `:block/title` is display text in the app runtime."
  [block]
  (or (:block/raw-title block) (:block/title block)))

(defn- deleted-block-content
  [block]
  (if (entity-util/asset? block)
    ""
    (or (stored-title block) "")))

(defn- replace-ref-with-deleted-block-title
  [block ref-raw-title]
  (let [block-content (deleted-block-content block)]
    (some-> ref-raw-title
            (string/replace (re-pattern (common-util/format "(?i){{embed \\(\\(%s\\)\\)\\s?}}" (str (:block/uuid block))))
                            block-content)

            (string/replace (block-ref/->block-ref (str (:block/uuid block)))
                            block-content)
            (string/replace (page-ref/->page-ref (str (:block/uuid block)))
                            block-content))))

(defn- content-ref-eids
  "Entity ids for `[[uuid]]` and `((uuid))` refs in `title`."
  [db title]
  (when (string? title)
    (let [page-ids (keep (fn [id]
                           (:db/id (d/entity db [:block/uuid id])))
                         (db-content/get-matched-ids title))
          block-ids (keep (fn [[_ id]]
                            (when (common-util/uuid-string? id)
                              (:db/id (d/entity db [:block/uuid (uuid id)]))))
                          (re-seq block-ref/block-ref-re title))]
      (distinct (concat page-ids block-ids)))))

(defn- unwrap-retracted-page-refs
  "Pages retracted in this tx cannot stay as id refs in copied titles."
  [db title retract-ids]
  (reduce
   (fn [title eid]
     (let [entity (d/entity db eid)]
       (if (and (entity-util/page? entity) (:block/uuid entity))
         (db-content/content-id-ref->page title [entity])
         title)))
   title
   retract-ids))

(defn- build-retracted-tx
  [db retracted-blocks extra-retract-ids skip-ref-title-rewrite?]
  (let [refs (->> (mapcat (fn [block] (:block/_refs block)) retracted-blocks)
                  (common-util/distinct-by :db/id))
        retract-ids (into (set (map :db/id retracted-blocks)) extra-retract-ids)]
    (mapcat
     (fn [ref]
       (let [id (:db/id ref)
             replaced-title (when-not (or skip-ref-title-rewrite? (contains? retract-ids id))
                              (when-let [raw-title (stored-title ref)]
                                (unwrap-retracted-page-refs
                                 db
                                 (reduce
                                  (fn [raw-title block]
                                    (replace-ref-with-deleted-block-title block raw-title))
                                  raw-title
                                  retracted-blocks)
                                 retract-ids)))
             retract-ref-tx (mapcat
                             (fn [block]
                               [[:db/retract (:db/id ref) :block/refs (:db/id block)]])
                             retracted-blocks)
             title-tx (when replaced-title
                        (into [[:db/add id :block/title replaced-title]]
                              (keep (fn [eid]
                                      (when-not (or (= id eid) (contains? retract-ids eid))
                                        [:db/add id :block/refs eid]))
                                    (content-ref-eids db replaced-title))))]
         (concat retract-ref-tx title-tx)))
     refs)))

(defn- block-entity?
  [entity]
  (and (:block/uuid entity)
       (:block/page entity)
       (not (entity-util/page? entity))))

(defn- retracted-entities
  [db txs]
  (->> txs
       (keep (fn [tx]
               (when (and (vector? tx)
                          (contains? #{:db.fn/retractEntity :db/retractEntity} (first tx)))
                 (d/entity db (second tx)))))
       (common-util/distinct-by :db/id)))

(def ^:private property-history-ref-attrs
  #{:logseq.property.history/block
    :logseq.property.history/property
    :logseq.property.history/ref-value})

(defn- property-history-entity?
  [entity]
  (boolean
   (and entity
        (or (:logseq.property.history/block entity)
            (:logseq.property.history/property entity)
            (:logseq.property.history/ref-value entity)
            (contains? entity :logseq.property.history/scalar-value)))))

(defn- property-history-ref-retracted-entities
  [db txs]
  (->> txs
       (keep (fn [tx]
               (when (and (vector? tx)
                          (= :db/retract (first tx))
                          (contains? property-history-ref-attrs (nth tx 2 nil)))
                 (let [entity (d/entity db (second tx))]
                   (when (property-history-entity? entity)
                     entity)))))
       (common-util/distinct-by :db/id)))

(defn- tx-entity-id
  [db eid]
  (cond
    (integer? eid)
    eid

    (vector? eid)
    (some-> (d/entity db eid) :db/id)))

(defn- vector-adds-by-eid
  [txs]
  (reduce (fn [result tx]
            (if (and (vector? tx)
                     (= :db/add (first tx))
                     (integer? (second tx)))
              (update result (second tx) assoc (nth tx 2) (nth tx 3))
              result))
          {}
          txs))

(defn- property-history-ref-retracted-ids
  [txs]
  (->> txs
       (keep (fn [tx]
               (when (and (vector? tx)
                          (= :db/retract (first tx))
                          (integer? (second tx))
                          (contains? property-history-ref-attrs (nth tx 2 nil)))
                 (second tx))))
       set))

(defn- new-property-history-retract-tx
  [db txs retracted-ids]
  (let [referencing-retracted-entity?
        (fn [history]
          (or (contains? retracted-ids
                         (tx-entity-id db (:logseq.property.history/block history)))
              (contains? retracted-ids
                         (tx-entity-id db (:logseq.property.history/property history)))
              (contains? retracted-ids
                         (tx-entity-id db (:logseq.property.history/ref-value history)))))
        map-retract-tx
        (keep (fn [tx]
                (when (and (map? tx)
                           (:block/uuid tx)
                           (property-history-entity? tx)
                           (referencing-retracted-entity? tx))
                  [:db/retractEntity [:block/uuid (:block/uuid tx)]]))
              txs)
        retracted-history-ref-ids (property-history-ref-retracted-ids txs)
        vector-retract-tx
        (->> (vector-adds-by-eid txs)
             (keep (fn [[eid tx-entity]]
                     (when (and (:block/uuid tx-entity)
                                (property-history-entity? tx-entity)
                                (or (contains? retracted-history-ref-ids eid)
                                    (referencing-retracted-entity? tx-entity)))
                       [:db/retractEntity eid]))))]
    (distinct (concat map-retract-tx vector-retract-tx))))

(defn- block-subtree-entities
  [root]
  (loop [pending [root]
         seen-ids #{}
         result []]
    (if-let [entity (first pending)]
      (if (or (nil? (:db/id entity))
              (contains? seen-ids (:db/id entity)))
        (recur (rest pending) seen-ids result)
        (recur (concat (rest pending)
                       (filter block-entity?
                               (entity-plus/lookup-kv-then-entity entity :block/_raw-parent)))
               (conj seen-ids (:db/id entity))
               (conj result entity)))
      result)))

(defn parent-op?
  "Whether a transaction item explicitly changes `:block/parent`."
  [tx]
  (cond
    (map? tx)
    (contains? tx :block/parent)

    (vector? tx)
    (and (contains? #{:db/add :db/retract :db/cas :db.fn/cas} (first tx))
         (= :block/parent (nth tx 2 nil)))

    :else false))

(defn- attached-to-page?
  [db attached-by-id eid]
  (let [[attached? path]
        (loop [id eid path #{}]
          (cond
            (nil? id) [false path]
            (contains? @attached-by-id id) [(get @attached-by-id id) path]
            (contains? path id) [false path]
            :else (let [entity (d/entity db id)
                        path (conj path id)]
                    (if (entity-util/page-anchor? entity)
                      [true path]
                      (recur (-> entity :block/parent :db/id) path)))))]
    (vswap! attached-by-id into (map #(vector % attached?)) path)
    attached?))

(defn detached-ids
  "Returns the ids in `candidate-ids` that have no path to a page once `txs`
  apply. `candidate-ids` are blocks in `db` under the blocks `txs` retract. A
  merge moves the merged block's children to the previous block in the same tx,
  so they stay attached and are not returned."
  [db txs candidate-ids]
  (if (and (seq candidate-ids) (some parent-op? txs))
    (let [db-after (:db-after (d/with db txs))
          attached-by-id (volatile! {})]
      (into [] (remove (partial attached-to-page? db-after attached-by-id)) candidate-ids))
    candidate-ids))

(defn expand-delete-blocks-tx
  "Adds retracts for the descendants of retracted blocks that `txs` leave
  without a path to a page."
  [db txs {:keys [outliner-op]}]
  (if (= :delete-blocks outliner-op)
    (let [subtree-ids (->> (retracted-entities db txs)
                           (filter block-entity?)
                           (mapcat block-subtree-entities)
                           (map :db/id))
          subtree-tx (map (fn [id] [:db/retractEntity id])
                          (detached-ids db txs subtree-ids))]
      (distinct (concat txs subtree-tx)))
    txs))

(defn- direct-cleanup-tx
  [db entities skip-ref-title-rewrite?]
  (let [retracted-blocks (filter block-entity? entities)
        retracted-history-self-entities (filter property-history-entity? entities)
        retracted-history-self-tx (map (fn [history] [:db/retractEntity (:db/id history)])
                                       retracted-history-self-entities)
        reaction-entities (->> entities
                               (mapcat :logseq.property.reaction/_target)
                               (common-util/distinct-by :db/id))
        retract-reactions-tx (map (fn [reaction] [:db/retractEntity (:db/id reaction)])
                                  reaction-entities)
        view-entities (->> entities
                           (mapcat :logseq.property/_view-for)
                           (common-util/distinct-by :db/id))
        history-entities (->> entities
                              (mapcat (fn [entity]
                                        (concat (:logseq.property.history/_block entity)
                                                (:logseq.property.history/_property entity)
                                                (:logseq.property.history/_ref-value entity))))
                              (common-util/distinct-by :db/id))
        retract-history-tx (map (fn [history] [:db/retractEntity (:db/id history)])
                                history-entities)
        cleanup-retract-ids (->> (concat entities
                                         retracted-history-self-entities
                                         reaction-entities
                                         view-entities
                                         history-entities)
                                 (keep :db/id)
                                 set)
        retracted-tx (build-retracted-tx db retracted-blocks cleanup-retract-ids skip-ref-title-rewrite?)
        delete-views (map (fn [view] [:db/retractEntity (:db/id view)]) view-entities)]
    (vec (concat retracted-tx delete-views retracted-history-self-tx retract-history-tx retract-reactions-tx))))

(defn- build-cleanup-tx
  [db txs skip-ref-title-rewrite?]
  (let [initial-entities (concat (retracted-entities db txs)
                                 (property-history-ref-retracted-entities db txs))]
    (loop [pending-entities initial-entities
           seen-ids #{}
           cleanup-tx (new-property-history-retract-tx db txs (set (map :db/id initial-entities)))]
      (if-let [entities (seq (remove #(contains? seen-ids (:db/id %))
                                     pending-entities))]
        (let [seen-ids' (into seen-ids (map :db/id) entities)
              next-tx (direct-cleanup-tx db entities skip-ref-title-rewrite?)]
          (recur (retracted-entities db next-tx) seen-ids' (into cleanup-tx next-tx)))
        (distinct cleanup-tx)))))

(defn update-refs-history
  "When an entity is deleted, related property history, views and reactions
   are deleted"
  [db txs {:keys [skip-ref-title-rewrite?]}]
  (seq (build-cleanup-tx db txs skip-ref-title-rewrite?)))
