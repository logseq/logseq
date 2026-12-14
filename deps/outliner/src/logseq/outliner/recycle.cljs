(ns logseq.outliner.recycle
  "Recycle-based soft delete helpers for DB graphs"
  (:require [datascript.core :as d]
            [logseq.common.util :as common-util]
            [logseq.common.uuid :as common-uuid]
            [logseq.db :as ldb]
            [logseq.db.common.delete-blocks :as delete-blocks]
            [logseq.db.common.entity-plus :as entity-plus]
            [logseq.db.common.initial-data :as common-initial-data]
            [logseq.db.common.order :as db-order]
            [logseq.outliner.tx-meta :as outliner-tx-meta]))

(def ^:private recycle-page-title "Recycle")
(def ^:private recovery-page-title "Recovered blocks")
(def ^:private retention-ms (* 30 24 3600 1000))
(def gc-interval-ms (* 24 3600 1000))

(defn- recycled?
  [entity]
  (some? (:logseq.property/deleted-at entity)))

(defn- build-system-page-tx
  [db-id title now]
  {:db/id db-id
   :block/uuid (common-uuid/gen-uuid :builtin-block-uuid title)
   :block/name (common-util/page-name-sanity-lc title)
   :block/title title
   :block/tags [:logseq.class/Page]
   :block/created-at now
   :block/updated-at now
   :logseq.property/built-in? true})

(defn- recycle-page
  [db]
  (ldb/get-built-in-page db recycle-page-title))

(defn- recycle-page-tag-tx
  [page]
  (when-not (ldb/internal-page? page)
    [[:db/add (:db/id page) :block/tags :logseq.class/Page]]))

(defn- ensure-recycle-page
  [db]
  (if-let [page (recycle-page db)]
    {:page page
     :page-id (:db/id page)
     :tx-data (vec (recycle-page-tag-tx page))}
    {:page nil
     :page-id "recycle-page"
     :tx-data [(assoc (build-system-page-tx "recycle-page" recycle-page-title (common-util/time-ms))
                      :logseq.property/hide? true)]}))

(defn- next-child-order
  [parent]
  (let [last-child (last (ldb/sort-by-order (:block/_parent parent)))]
    (db-order/gen-key (:block/order last-child) nil)))

(defn- maybe-assoc-ref
  [m k entity]
  (if (and entity (:db/id entity))
    (assoc m k (:db/id entity))
    m))

(defn- maybe-assoc
  [m k v]
  (if (some? v)
    (assoc m k v)
    m))

(defn- resolve-entity
  [db value]
  (cond
    (and value (:db/id value)) value
    (int? value) (d/entity db value)
    (vector? value) (d/entity db value)
    :else nil))

(defn- block-subtree
  [db block]
  (let [ids (cons (:db/id block)
                  (common-initial-data/get-block-full-children-ids db (:db/id block)))]
    (keep #(d/entity db %) ids)))

(defn- block-children
  [block]
  (entity-plus/lookup-kv-then-entity block :block/_raw-parent))

(defn- page-descendants
  [page]
  (loop [pages [page]
         result []]
    (if-let [page' (first pages)]
      (let [children (->> (block-children page')
                          (filter ldb/page?)
                          ldb/sort-by-order)]
        (recur (concat (rest pages) children)
               (conj result page')))
      result)))

(defn- page-block-subtree-ids
  [db page]
  (let [root-blocks (->> (concat (:block/_page page)
                                 (remove ldb/page? (block-children page)))
                         (common-util/distinct-by :db/id)
                         ldb/sort-by-order)]
    (->> root-blocks
         (mapcat (fn [block]
                   (map :db/id (block-subtree db block)))))))

(defn- page-tree-ids
  [db page]
  (->> (page-descendants page)
       (mapcat (fn [page']
                 (cons (:db/id page')
                       (page-block-subtree-ids db page'))))
       distinct))

(defn- deleted-by-id
  [db deleted-by-uuid]
  (some-> deleted-by-uuid
          (#(d/entity db [:block/uuid %]))
          :db/id))

(defn- with-delete-cleanup-tx
  [db tx-data]
  (distinct (concat tx-data (delete-blocks/update-refs-history db tx-data {}))))

(defn deletion-options
  "Record the time and identity of a deletion before applying it."
  [opts]
  (cond-> opts
    (nil? (:now-ms opts))
    (assoc :now-ms (common-util/time-ms))

    (not (contains? opts :deletion-id))
    (assoc :deletion-id (str (random-uuid)))))

(defn deletion-stamp
  [root]
  (when-let [deleted-at (:logseq.property/deleted-at root)]
    [deleted-at (:logseq.property.recycle/deletion-id root)]))

(defn recycle-blocks-tx-data
  [db blocks opts]
  (let [{:keys [page page-id tx-data]} (ensure-recycle-page db)
        {:keys [deleted-by-uuid now-ms deletion-id]} (deletion-options opts)
        deleted-by-id' (deleted-by-id db deleted-by-uuid)
        [recycle-tx _previous-order]
        (reduce
         (fn [[txs previous-order] block]
           (let [subtree (block-subtree db block)
                 order (db-order/gen-key previous-order nil)
                 root-tx (cond-> {:db/id (:db/id block)
                                  :block/parent page-id
                                  :block/page page-id
                                  :block/order order
                                  :logseq.property/deleted-at now-ms}
                           true
                           (maybe-assoc :logseq.property.recycle/deletion-id deletion-id)
                           true
                           (maybe-assoc-ref :logseq.property/deleted-by-ref (d/entity db deleted-by-id'))
                           true
                           (maybe-assoc-ref :logseq.property.recycle/original-parent (:block/parent block))
                           true
                           (maybe-assoc-ref :logseq.property.recycle/original-page (:block/page block))
                           true
                           (maybe-assoc :logseq.property.recycle/original-order (:block/order block)))
                 subtree-page-tx (map (fn [node]
                                        {:db/id (:db/id node)
                                         :block/page page-id})
                                      subtree)]
             [(into txs (cons root-tx (rest subtree-page-tx))) order]))
         [[] (some->> page :block/_parent ldb/sort-by-order last :block/order)]
         blocks)]
    (concat tx-data recycle-tx)))

(defn recycle-page-tx-data
  [db page {:keys [deleted-by-uuid] :as opts}]
  (let [{recycle-page-id :page-id
         recycle-page-init-tx-data :tx-data
         recycle-page-existing :page} (ensure-recycle-page db)
        deleted-by-db-id (deleted-by-id db deleted-by-uuid)
        {:keys [now-ms deletion-id]} (deletion-options opts)]
    (concat recycle-page-init-tx-data
            [(cond-> {:db/id (:db/id page)
                      :block/parent recycle-page-id
                      :block/order (if recycle-page-existing
                                     (next-child-order recycle-page-existing)
                                     (db-order/gen-key nil nil))
                      :logseq.property/deleted-at now-ms}
               true
               (maybe-assoc :logseq.property.recycle/deletion-id deletion-id)
               true
               (maybe-assoc-ref :logseq.property/deleted-by-ref (d/entity db deleted-by-db-id))
               true
               (maybe-assoc-ref :logseq.property.recycle/original-parent (:block/parent page))
               true
               (maybe-assoc-ref :logseq.property.recycle/original-page page)
               true
               (maybe-assoc :logseq.property.recycle/original-order (:block/order page)))])))

(defn- restore-order
  [target-parent]
  (next-child-order target-parent))

(defn- recovery-target
  [db root]
  (if-let [page (ldb/get-built-in-page db recovery-page-title)]
    {:parent-id (:db/id page)
     :page-id (:db/id page)
     :order (restore-order page)}
    {:parent-id "recovery-page"
     :page-id "recovery-page"
     :order (db-order/gen-key nil nil)
     :page-tx [(build-system-page-tx "recovery-page" recovery-page-title
                                     (:logseq.property/deleted-at root))]}))

(defn- restore-target
  [db root]
  (let [original-parent (resolve-entity db (:logseq.property.recycle/original-parent root))
        original-page (resolve-entity db (:logseq.property.recycle/original-page root))
        parent-valid? (and original-parent
                           (not (ldb/recycled? original-parent))
                           (d/entity db (:db/id original-parent)))
        parent-pending? (and original-parent (not parent-valid?))]
    (cond
      (ldb/page? root)
      {:parent-id (when parent-valid? (:db/id original-parent))
       :order (or (:logseq.property.recycle/original-order root)
                  (when parent-valid? (restore-order original-parent)))
       :parent-pending? parent-pending?}

      parent-valid?
      {:parent-id (:db/id original-parent)
       :page-id (:db/id (if (ldb/page? original-parent) original-parent (:block/page original-parent)))
       :order (or (:logseq.property.recycle/original-order root)
                  (restore-order original-parent))}

      (and original-page
           (d/entity db (:db/id original-page))
           (not (ldb/recycled? original-page)))
      {:parent-id (:db/id original-page)
       :page-id (:db/id original-page)
       :order (restore-order original-page)}

      :else
      (recovery-target db root))))

(defn- awaiting-original-parent?
  [db child]
  (let [parent (:block/parent child)
        recycle (recycle-page db)]
    (or (nil? parent)
        (recycled? parent)
        (and recycle (= (:db/id parent) (:db/id recycle))))))

(defn- relink-waiting-children-tx
  "Re-attach live children that still record this page as their recycle original parent."
  [db parent]
  (let [children (->> (:logseq.property.recycle/_original-parent parent)
                      (remove recycled?)
                      (remove #(= (:db/id %) (:db/id parent))))]
    (when (seq children)
      (first
       (reduce
        (fn [[txs last-order] child]
          (let [awaiting? (awaiting-original-parent? db child)
                order (when awaiting?
                        (or (:logseq.property.recycle/original-order child)
                            (db-order/gen-key last-order nil)))
                clear [[:db/retract (:db/id child) :logseq.property.recycle/original-parent]
                       [:db/retract (:db/id child) :logseq.property.recycle/original-page]
                       [:db/retract (:db/id child) :logseq.property.recycle/original-order]]
                attach (when awaiting?
                         [{:db/id (:db/id child)
                           :block/parent (:db/id parent)
                           :block/order order}])]
            [(into txs (concat attach clear))
             (or order last-order)]))
        [[] (some-> parent :block/_parent ldb/sort-by-order last :block/order)]
        children)))))

(defn ^:api restore-tx-data
  [db root]
  (when-let [{:keys [parent-id page-id order parent-pending? page-tx]} (when (recycled? root)
                                                                      (restore-target db root))]
    (let [subtree (when-not (ldb/page? root)
                    (block-subtree db root))
          clear-structure [[:db/retract (:db/id root) :block/parent]
                           [:db/retract (:db/id root) :block/order]
                           (when-not (ldb/page? root)
                             [:db/retract (:db/id root) :block/page])]
          clear-meta (cond-> [[:db/retract (:db/id root) :logseq.property/deleted-at]
                              [:db/retract (:db/id root) :logseq.property.recycle/deletion-id]
                              [:db/retract (:db/id root) :logseq.property/deleted-by-ref]
                              [:db/retract (:db/id root) :logseq.property.recycle/original-page]]
                       (not parent-pending?)
                       (into [[:db/retract (:db/id root) :logseq.property.recycle/original-parent]
                              [:db/retract (:db/id root) :logseq.property.recycle/original-order]]))
          root-tx (cond-> {:db/id (:db/id root)}
                    parent-id
                    (assoc :block/parent parent-id)
                    order
                    (assoc :block/order order)
                    page-id
                    (assoc :block/page page-id))
          subtree-page-tx (when (seq subtree)
                            (map (fn [node]
                                   {:db/id (:db/id node)
                                    :block/page page-id})
                                 subtree))
          relink-tx (when (ldb/page? root)
                      (mapcat #(relink-waiting-children-tx db %) (page-descendants root)))]
      (concat page-tx clear-structure [root-tx] subtree-page-tx (remove nil? clear-meta) relink-tx))))

(defn ^:api restore!
  [conn root-uuid]
  (when-let [root (d/entity @conn [:block/uuid root-uuid])]
    (when-let [tx-data (seq (restore-tx-data @conn root))]
      (ldb/transact! conn tx-data {:outliner-op :restore-recycled})
      true)))

(defn ^:api permanently-delete-tx-data
  [db root]
  (when (and root (recycled? root))
    (some->> (if (ldb/page? root)
               (keep (fn [id]
                       (some-> (d/entity db id) :block/uuid))
                     (page-tree-ids db root))
               (keep :block/uuid (block-subtree db root)))
             (map (fn [block-uuid]
                    [:db/retractEntity [:block/uuid block-uuid]]))
             distinct
             seq
             (with-delete-cleanup-tx db)
             seq)))

(defn ^:api permanently-delete!
  [conn root-uuid]
  (when-let [root (d/entity @conn [:block/uuid root-uuid])]
    (when-let [tx-data (permanently-delete-tx-data @conn root)]
      (ldb/transact! conn tx-data
                     (outliner-tx-meta/ensure-outliner-ops
                      {:outliner-op :recycle-delete-permanently}
                      [:recycle-delete-permanently [root-uuid (deletion-stamp root)]]))
      true)))

(defn- expired-roots
  [db {:keys [now-ms] :or {now-ms (common-util/time-ms)}}]
  (let [cutoff (- now-ms retention-ms)]
    (->>
     (d/q '[:find [?e ...]
            :in $ ?cutoff
            :where
            [?e :logseq.property/deleted-at ?deleted-at]
            [(<= ?deleted-at ?cutoff)]]
          db cutoff)
     (map #(d/entity db %))
     (filter recycled?)
     (mapv (fn [root]
             (into [(:block/uuid root)] (deletion-stamp root)))))))

(defn ^:api gc-tx-data
  [db roots]
  ;; Skip nodes restored or deleted again since GC selected them.
  ;; A new deletion starts a new retention period.
  (->> roots
       (keep (fn [[id deleted-at deletion-id]]
               (when-let [root (d/entity db [:block/uuid id])]
                 (when (= [deleted-at deletion-id] (deletion-stamp root))
                   root))))
       (mapcat (fn [root]
                 (if (ldb/page? root)
                   (page-tree-ids db root)
                   (map :db/id (block-subtree db root)))))
       distinct
       (map (fn [id] [:db/retractEntity id]))
       seq
       (with-delete-cleanup-tx db)))

(defn ^:api gc!
  [conn opts]
  (let [db @conn
        roots (expired-roots db opts)]
    (when-let [tx-data (seq (gc-tx-data db roots))]
      (ldb/transact! conn tx-data {:outliner-op :recycle-gc
                                   :outliner-ops [[:recycle-gc [roots]]]
                                   :gen-undo-ops? false})
      true)))
