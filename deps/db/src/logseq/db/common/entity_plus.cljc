(ns logseq.db.common.entity-plus
  "Add map ops such as assoc/dissoc to datascript Entity.
   The db-based-graph? checks are still in this ns because it's unclear which of these
   lower level fns are still used by the graph-parser.

   NOTE: This doesn't work for nbb/sci yet because of https://github.com/babashka/sci/issues/639"
  ;; Disable clj linters since we don't support clj
  #?(:clj {:clj-kondo/config {:linters {:unresolved-namespace {:level :off}
                                        :unresolved-symbol {:level :off}}}})
  (:require #?(:org.babashka/nbb [datascript.db])
            [cljs.core]
            [clojure.data :as data]
            [datascript.core :as d]
            [datascript.impl.entity :as entity :refer [Entity]]
            [logseq.common.util.date-time :as date-time-util]
            [logseq.db.frontend.content :as db-content]
            [logseq.db.frontend.entity-util :as entity-util]
            [logseq.db.frontend.property :as db-property]))

(def nil-db-ident-entities
  "No such entities with these :db/ident, but `(d/entity <db> <ident>)` has been called somewhere."
  #{:block/tx-id :block/uuid :block/journal-day :block/_refs :block/level :block/heading-level
    :block/warning :block/name
    :block.temp/ast-title :block.temp/load-status :block.temp/has-children? :block.temp/ast-body

    :db/valueType :db/cardinality :db/ident :db/index

    :logseq.property/_query})

(def immutable-db-ident-entities
  "These db-ident entities are immutable,
  it means `(db/entity :block/title)` always return same result"
  #{:block/link :block/updated-at :block/refs :block/closed-value-property
    :block/created-at :block/collapsed? :block/tags :block/title
    :block/parent :block/order :block/page

    :logseq.property/created-from-property
    :logseq.property/icon
    :logseq.property.asset/type
    :logseq.property.asset/checksum
    :logseq.property.node/display-type

    :logseq.kv/db-type})

(assert (empty? (last (data/diff immutable-db-ident-entities nil-db-ident-entities))))

(def lookup-entity @#'entity/lookup-entity)

(def ^:private *seen-immutable-entities (volatile! {}))

(defn reset-immutable-entities-cache!
  []
  (vreset! *seen-immutable-entities {}))

(defonce *reset-cache-background-task-running-f (atom nil))

(defn entity-memoized
  [db eid]
  (if (and (qualified-keyword? eid) (not (exists? js/process))) ; don't memoize on node
    (when-not (contains? nil-db-ident-entities eid) ;fast return nil
      (let [f @*reset-cache-background-task-running-f]
        (if (and (fn? f)
                 (f :logseq.db.common.entity-plus/reset-immutable-entities-cache!)
                 (contains? immutable-db-ident-entities eid)) ;return cache entity if possible which isn't nil
          (or (get @*seen-immutable-entities eid)
              (let [r (d/entity db eid)]
                (when r (vswap! *seen-immutable-entities assoc eid r))
                r))
          (d/entity db eid))))
    (d/entity db eid)))

(defn unsafe->Entity
  "Faster version of d/entity without checking e exists.
  Only use it in performance-critical areas and where the existence of 'e' is confirmed."
  [db e]
  {:pre [(pos-int? e)]}
  (Entity. db e (volatile! false) (volatile! {})))

(defn db-based-graph?
  "Whether the current graph is db-only. This should only be used in contexts
   where both DB and file graph databases are possible e.g. graph-parser"
  [db]
  (when db
    (identical? "db" (:kv/value (entity-memoized db :logseq.kv/db-type)))))

(defn- get-journal-title
  "Journal headings follow the current title-format, not the stored datom."
  [db e]
  (date-time-util/int->journal-title
   (:block/journal-day e)
   (or (:logseq.property.journal/title-format (entity-memoized db :logseq.class/Journal))
       date-time-util/default-journal-title-formatter)))

(defn- get-block-title
  [^Entity e k default-value]
  (let [db (.-db e)
        db-based? (db-based-graph? db)]
    (if (and db-based? (entity-util/journal? e))
      (get-journal-title db e)
      (or
       (get (.-kv e) k)
       (if db-based?
         (let [result (lookup-entity e k default-value)
               ;; Replace title for pages only, otherwise it'll recursively
               ;; replace block id refs if there're cycle references of blocks
               refs (:block/refs e)
               result' (if (and (string? result) refs)
                         (db-content/id-ref->title-ref result refs
                                                       {:db db
                                                        :replace-pages-with-same-name? false})
                         result)]
           (or result' default-value))
         (lookup-entity e k default-value))))))

(defn- entity-class-ids
  "Ids of the entity's tags plus all their ancestor classes via
   :logseq.property.class/extends."
  [db eid]
  (let [tag-ids (set (map :v (d/datoms db :eavt eid :block/tags)))]
    (loop [frontier tag-ids
           seen tag-ids]
      (if (empty? frontier)
        seen
        (let [extends-ids (into #{}
                                (comp (mapcat #(d/datoms db :eavt % :logseq.property.class/extends))
                                      (map :v))
                                frontier)
              new-ids (into #{} (remove seen) extends-ids)]
          (recur new-ids (into seen new-ids)))))))

(defn- property-default-applies?
  "A default defined on a class-declared property only applies to members of
   those classes. Properties declared by no class keep their global default."
  [db eid property-eid]
  (let [declaring-class-ids (set (map :e (d/datoms db :avet :logseq.property.class/properties property-eid)))]
    (or (empty? declaring-class-ids)
        (some declaring-class-ids (entity-class-ids db eid)))))

(defn- lookup-kv-with-default-value
  [db ^Entity e k default-value]
  (or
   ;; from kv
   (get (.-kv e) k)
   ;; from db
   (let [result (lookup-entity e k default-value)]
     (if (some? result)
       result
       ;; property default value
       (when (qualified-keyword? k)
         (when-let [property (entity-memoized db k)]
           (let [property-type (lookup-entity property :logseq.property/type nil)
                 property-default (if (keyword-identical? :checkbox property-type)
                                    (lookup-entity property :logseq.property/scalar-default-value nil)
                                    (lookup-entity property :logseq.property/default-value nil))]
             (when (and (some? property-default)
                        (property-default-applies? db (.-eid e) (:db/id property)))
               property-default))))))))

(defn- get-property-keys
  [^Entity e]
  (let [db (.-db e)]
    (if (db-based-graph? db)
      (->> (map :a (d/datoms db :eavt (.-eid e)))
           distinct
           (filter db-property/property?))
      (keys (lookup-entity e :block/properties nil)))))

(defn- get-properties
  [^Entity e]
  (let [db (.-db e)]
    (if (db-based-graph? db)
      (lookup-entity e :block/properties
                     (->> (into {} e)
                          (filter (fn [[k _]] (db-property/property? k)))
                          (into {})))
      (lookup-entity e :block/properties nil))))

;; (defonce *id->k-frequency (atom {}))
(defn lookup-kv-then-entity
  ([e k] (lookup-kv-then-entity e k nil))
  ([^Entity e k default-value]
   (try
     (when k
       ;; (swap! *id->k-frequency update-in [(.-eid e) k] inc)
       (let [db (.-db e)]
         (case k
           :block/raw-title
           (if (and (db-based-graph? db) (entity-util/journal? e))
             (get-journal-title db e)
             (lookup-entity e :block/title default-value))

           :block/properties
           (get-properties e)

           :block.temp/property-keys
           (get-property-keys e)

           :block/title
           (get-block-title e k default-value)

           :block/_parent
           (->> (lookup-entity e k default-value)
                (remove (fn [e] (or (:logseq.property/created-from-property e)
                                    (:block/closed-value-property e))))
                seq)

           :block/_raw-parent
           (lookup-entity e :block/_parent default-value)

           :property/closed-values
           (some->> (lookup-entity e :block/_closed-value-property default-value)
                    (remove entity-util/recycled?)
                    (sort-by :block/order))

           (lookup-kv-with-default-value db e k default-value))))
     (catch :default e
       (js/console.error e)))))

(defn- cache-with-kv
  [^js this]
  (let [v @(.-cache this)]
    (concat (seq v)
            (seq (.-kv this)))))

(defn- entity-ish? [x]
  (instance? Entity x))

(defn- ->printable
  "Convert values so printing won't recurse forever:
   - Entity => {:db/id eid}
   - coll of Entity => coll of {:db/id ...}
   - maps are walked (rare but safe)"
  [x]
  (cond
    (entity-ish? x)
    {:db/id (.-eid ^Entity x)}

    (map? x)
    (reduce-kv (fn [m k v] (assoc m k (->printable v))) {} x)

    (sequential? x)
    (map ->printable x)

    (set? x)
    (into #{} (map ->printable x))

    :else x))

#?(:org.babashka/nbb
   nil
   :default
   (extend-type Entity
     cljs.core/IEncodeJS
     (-clj->js [_this] nil)                 ; avoid `clj->js` overhead when entity is passed to React components
     (-key->js [_this] nil)

     IAssociative
     (-assoc [this k v]
       (assert (keyword? k) "attribute must be keyword")
       (set! (.-kv this) (assoc (.-kv this) k v))
       this)
     (-contains-key? [e k] (not= ::nf (lookup-kv-then-entity e k ::nf)))

     IMap
     (-dissoc [this k]
       (assert (keyword? k) (str "attribute must be keyword: " k))
       (set! (.-kv this) (dissoc (.-kv this) k))
       this)

     ISeqable
     (-seq [this]
       (entity/touch this)
       (cache-with-kv this))

     IPrintWithWriter
     (-pr-writer [this writer opts]
       ;; Touch ONLY this entity, to materialize its forward attrs
       (entity/touch this)
       (let [m0 (into {} (cache-with-kv this))
             m  (-> (reduce-kv (fn [m k v] (assoc m k (->printable v))) {} m0)
                    (assoc :db/id (.-eid this)))]
         (-pr-writer m writer opts)))

     ICollection
     (-conj [this entry]
       (if (vector? entry)
         (let [[k v] entry]
           (-assoc this k v))
         (reduce (fn [this [k v]]
                   (-assoc this k v)) this entry)))

     ILookup
     (-lookup
       ([this attr] (lookup-kv-then-entity this attr))
       ([this attr not-found] (lookup-kv-then-entity this attr not-found)))))
