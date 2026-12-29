(ns logseq.db-sync.order
  (:require [datascript.core :as d]
            [logseq.db.common.order :as db-order]))

;; Closed choices, property values and ordinary children can share a
;; parent, but each list allocates its own fractional order keys.
(defn- sibling-list [block]
  (if (seq (:block/closed-value-property block))
    :block/closed-value-property
    (:db/id (:logseq.property/created-from-property block))))

(defn- repair-parent [db [parent updates]]
  (let [by-list (reduce (fn [acc {:keys [e]}]
                          (let [block (d/entity db e)]
                            (if-let [order (:block/order block)]
                              (update-in acc [(sibling-list block) order] conj block)
                              acc)))
                        {} (d/datoms db :avet :block/parent parent))]
    (mapcat (fn [[list-id order]]
              (let [orders (get by-list list-id)
                    tied (get orders order)]
                (when (next tied)
                  ;; Datoms are in entity-id order. Bound the repair by the
                  ;; nearest greater key so it cannot cross another sibling.
                  (let [end (first (sort (filter #(pos? (compare % order)) (keys orders))))
                        new-orders (db-order/gen-n-keys (count tied) order end)]
                    (map (fn [block key] [:db/add (:db/id block) :block/order key])
                         (sort-by :block/uuid tied) new-orders)))))
            updates)))

(defn fix-duplicate-orders! [conn tx-data tx-meta]
  (let [db @conn
        updates (reduce (fn [acc {:keys [e a v added]}]
                          (if (and (= a :block/order) added e v)
                            (let [block (d/entity db e)
                                  parent (:db/id (:block/parent block))]
                              (if (and parent (:block/uuid block))
                                (update acc parent (fnil conj #{}) [(sibling-list block) v])
                                acc))
                            acc))
                        {} tx-data)
        fixes (mapcat (partial repair-parent db) updates)]
    (when (seq fixes)
      (d/transact! conn fixes (assoc tx-meta :op :fix-duplicate-order)))))
