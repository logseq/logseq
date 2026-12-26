(ns frontend.worker.plain-value
  "Plain value conversion helpers for db worker responses."
  (:require [clojure.string :as string]
            [clojure.walk :as walk]
            [datascript.core :as d]
            [datascript.impl.entity :as de]
            [logseq.db :as ldb]
            [logseq.db.frontend.property :as db-property]))

(defn stress-uuid-presence
  [db uuids]
  (mapv #(boolean (d/entid db [:block/uuid %])) (take 3 uuids)))

(defn- class-extends-summaries
  "Ancestor class identities for renderer card detection (Card + structured children)."
  [entity]
  (when (ldb/class? entity)
    (into []
          (keep (fn [parent]
                  (when-let [ident (:db/ident parent)]
                    {:db/ident ident})))
          (ldb/get-class-extends entity))))

(defn- ref-value->summary
  [db value]
  (if-let [entity (d/entity db value)]
    (let [raw-title (or (:block/raw-title entity) (:block/title entity))
          property-value-datom (first (d/datoms db :eavt (:db/id entity) :logseq.property/value))
          tag-idents (into []
                           (keep (fn [datom]
                                   (:db/ident (d/entity db (:v datom)))))
                           (d/datoms db :eavt (:db/id entity) :block/tags))
          class-extends (class-extends-summaries entity)]
      (cond-> {:db/id (:db/id entity)}
        (seq tag-idents)
        (assoc :block/tags tag-idents)
        (:block/uuid entity)
        (assoc :block/uuid (:block/uuid entity))
        raw-title
        (assoc :block/title raw-title
               :block/raw-title raw-title)
        (:block/name entity)
        (assoc :block/name (:block/name entity))
        (:block/journal-day entity)
        (assoc :block/journal-day (:block/journal-day entity))
        (:logseq.property/icon entity)
        (assoc :logseq.property/icon (:logseq.property/icon entity))
        (:logseq.property/choice-checkbox-state entity)
        (assoc :logseq.property/choice-checkbox-state (:logseq.property/choice-checkbox-state entity))
        property-value-datom
        (assoc :logseq.property/value (:v property-value-datom))
        (:logseq.property.asset/type entity)
        (assoc :logseq.property.asset/type (:logseq.property.asset/type entity))
        (:logseq.property.asset/width entity)
        (assoc :logseq.property.asset/width (:logseq.property.asset/width entity))
        (:logseq.property.asset/height entity)
        (assoc :logseq.property.asset/height (:logseq.property.asset/height entity))
        (:logseq.property.asset/resize-metadata entity)
        (assoc :logseq.property.asset/resize-metadata
               (:logseq.property.asset/resize-metadata entity))
        (:logseq.property.asset/external-url entity)
        (assoc :logseq.property.asset/external-url
               (:logseq.property.asset/external-url entity))
        (:db/ident entity)
        (assoc :db/ident (:db/ident entity))
        (seq class-extends)
        (assoc :logseq.property.class/extends class-extends)))
    {:db/id value}))

(defn- ref-attr?
  [db attr]
  (= :db.type/ref
     (or (get-in (d/schema db) [attr :db/valueType])
         (:db/valueType (d/entity db attr)))))

(defn- many-attr?
  [db attr]
  (= :db.cardinality/many
     (or (get-in (d/schema db) [attr :db/cardinality])
         (:db/cardinality (d/entity db attr)))))

(defn node-property-target-id
  "Resolves a :node property value to the id of the node it targets. :node
   values are often stored as hidden property value blocks whose :block/title
   is the target's uuid; direct node refs resolve to themselves. A value block
   only stands in for its target through the property that created it, so
   property-ident must match the value block's creator."
  [db value-id property-ident]
  (let [property-value (d/entity db value-id)]
    (if (= property-ident
           (:db/ident (:logseq.property/created-from-property property-value)))
      (let [title (:block/title property-value)]
        (if-let [target-uuid (some-> title parse-uuid)]
          (let [target (d/entity db [:block/uuid target-uuid])]
            (assert target (str "Missing node property target: " title))
            (:db/id target))
          value-id))
      value-id)))

(defn attribute-value->plain
  [db attr value]
  (if (ref-attr? db attr)
    (let [property (d/entity db attr)
          ref-id (if (= :node (:logseq.property/type property))
                   (node-property-target-id db value attr)
                   value)]
      (ref-value->summary db ref-id))
    value))

(defn- number->letters
  [n]
  (when (pos? n)
    (loop [n n
           result ""]
      (if (pos? n)
        (let [offset (mod (dec n) 26)
              ch (.fromCharCode js/String (+ 65 offset))]
          (recur (quot (- n offset) 26) (str ch result)))
        result))))

(defn- number->roman
  [n]
  (when (pos? n)
    (let [pairs [[1000 "M"] [900 "CM"] [500 "D"] [400 "CD"]
                 [100 "C"] [90 "XC"] [50 "L"] [40 "XL"]
                 [10 "X"] [9 "IX"] [5 "V"] [4 "IV"] [1 "I"]]]
      (loop [n n
             [[value numeral] & more] pairs
             result ""]
        (cond
          (zero? n) result
          (>= n value) (recur (- n value) pairs (str result numeral))
          :else (recur n more result))))))

(defn- order-list-type-label
  [value]
  (cond
    (string? value) value
    (keyword? value) (name value)
    :else (or (:block/title value)
              (:block/name value)
              (some-> (:db/ident value) name))))

(defn order-list-type
  [block]
  (some-> (:logseq.property/order-list-type block)
          order-list-type-label
          string/lower-case))

(def ^:private unsafe-plain-attrs
  #{:block/properties
    :block/properties-text-values})

(defn order-list-index
  [block target-order-list-type]
  (let [order-block? (fn [block]
                       (= target-order-list-type (order-list-type block)))
        prev-block-fn ldb/get-left-sibling
        prev-block (prev-block-fn block)]
    (letfn [(order-sibling-list [b]
              (lazy-seq
               (when (order-block? b)
                 (cons b (order-sibling-list (prev-block-fn b))))))
            (order-parent-list [b]
              (lazy-seq
               (when (order-block? b)
                 (cons b (order-parent-list (:block/parent b))))))]
      (let [idx (if prev-block
                  (count (order-sibling-list block))
                  1)
            order-parents-count (dec (count (order-parent-list block)))
            delta (if (neg? order-parents-count) 0 (mod order-parents-count 3))]
        (cond
          (zero? delta) idx
          (= delta 1) (some-> (number->letters idx) string/lower-case)
          :else (number->roman idx))))))

(defn entity-forward-map
  [db entity {:keys [properties exclude-attrs include-derived?]
              :or {include-derived? true}}]
  (when entity
    (let [property-set (some-> properties set)
          excluded-attrs (set exclude-attrs)
          raw-title (or (:block/raw-title entity)
                        (:block/title entity)
                        (:block/name entity))
          list-type (order-list-type entity)
          datoms (cond->> (d/datoms db :eavt (:db/id entity))
                   true
                   (remove #(or (contains? unsafe-plain-attrs (:a %))
                                (contains? excluded-attrs (:a %))))

                   (seq property-set)
                   (filter #(contains? property-set (:a %))))
          result (reduce
                  (fn [m {:keys [a v]}]
                    (let [v' (attribute-value->plain db a v)]
                      (if (many-attr? db a)
                        (update m a (fnil conj []) v')
                        (assoc m a v'))))
                  {:db/id (:db/id entity)}
                  datoms)
          own-property-keys (when include-derived?
                              (->> (d/datoms db :eavt (:db/id entity))
                                   (map :a)
                                   distinct
                                   (filter db-property/property?)
                                   vec))
          alias-source (when include-derived?
                         (first (:block/_alias entity)))]
      (cond-> result
        include-derived?
        (assoc :block.temp/property-keys own-property-keys)

        raw-title
        (assoc :block/title raw-title
               :block/raw-title raw-title)

        (and include-derived? list-type)
        (assoc :block.temp/order-list-index
               (order-list-index entity list-type))

        alias-source
        (assoc :block/alias-source-page-id (:db/id alias-source)
               :block/alias-source-page-uuid (:block/uuid alias-source)
               :block/alias-source-page-class? (boolean (ldb/class? alias-source)))))))

(defn- ref-db-id
  [value]
  (cond
    (map? value) (:db/id value)
    (integer? value) value
    :else nil))

(defn- ref-uuid
  [value]
  (when (map? value)
    (:block/uuid value)))

(defn- ref-ident
  [value]
  (when (map? value)
    (:db/ident value)))

(defn- with-explicit-ref-fields
  [m]
  (let [alias-source (first (:block/_alias m))]
    (cond-> m
      (contains? m :block/parent)
      (assoc :block/parent-id (ref-db-id (:block/parent m))
             :block/parent-uuid (ref-uuid (:block/parent m)))

      (contains? m :block/page)
      (assoc :block/page-id (ref-db-id (:block/page m))
             :block/page-uuid (ref-uuid (:block/page m))
             :block/page-name (when (map? (:block/page m))
                                (:block/name (:block/page m))))

      (contains? m :block/link)
      (assoc :block/link-id (ref-db-id (:block/link m)))

      (contains? m :logseq.property/query)
      (assoc :logseq.property/query-id (ref-db-id (:logseq.property/query m)))

      (contains? m :logseq.property/view-for)
      (assoc :logseq.property/view-for-id (ref-db-id (:logseq.property/view-for m)))

      (contains? m :logseq.property.view/type)
      (assoc :logseq.property.view/type-id (ref-db-id (:logseq.property.view/type m))
             :logseq.property.view/type-ident (ref-ident (:logseq.property.view/type m)))

      (contains? m :logseq.property.view/gallery-asset-property)
      (assoc :logseq.property.view/gallery-asset-property-ident
             (ref-ident (:logseq.property.view/gallery-asset-property m)))

      (contains? m :logseq.property/_view-for)
      (assoc :logseq.property/views (:logseq.property/_view-for m))

      (contains? m :block/_alias)
      (assoc :block/alias-source-page-id (ref-db-id alias-source)
             :block/alias-source-page-uuid (ref-uuid alias-source)
             :block/alias-source-page-class? (boolean (and alias-source
                                                           (ldb/class? alias-source))))

      (contains? m :logseq.property/_query)
      (assoc :logseq.property/query-block? (seq (:logseq.property/_query m)))

      (contains? m :logseq.property.comments/_blocks)
      (assoc :block/comment-threads (:logseq.property.comments/_blocks m))

      (contains? m :logseq.property/description)
      (assoc :logseq.property/description-title
             (when (map? (:logseq.property/description m))
               (:block/title (:logseq.property/description m))))

      (contains? m :logseq.property.recycle/original-page)
      (assoc :logseq.property.recycle/original-page-title
             (when (map? (:logseq.property.recycle/original-page m))
               (:block/title (:logseq.property.recycle/original-page m)))))))

(defn with-explicit-ref-fields-recursive
  [form]
  (walk/postwalk
   (fn [value]
     (if (map? value)
       (with-explicit-ref-fields value)
       value))
   form))

(defn entity->plain-map
  "Transit-safe entity map for worker->renderer payloads.

  `entity-util/entity->map` leaves nested Entities in place. Transit then
  writes each Entity from its realized cache, which is often only `{:db/id}`.
  Renderer predicates such as `frontend.util.entity/class?` need `:db/ident`
  on `:block/tags`, so summarize refs before leaving the worker."
  [db entity]
  (some-> (entity-forward-map db entity {})
          with-explicit-ref-fields-recursive))

(declare worker-plain-value)

(defn- worker-plain-map
  [db m]
  (with-explicit-ref-fields
    (persistent!
     (reduce-kv
      (fn [result k v]
        (assoc! result k (worker-plain-value db v)))
      (transient {})
      m))))

(defn worker-plain-value
  [db value]
  (cond
    (de/entity? value)
    (worker-plain-map db (entity-forward-map db value {}))

    (map? value)
    (worker-plain-map db value)

    (vector? value)
    (mapv #(worker-plain-value db %) value)

    (set? value)
    (set (map #(worker-plain-value db %) value))

    (sequential? value)
    (mapv #(worker-plain-value db %) value)

    :else
    value))
