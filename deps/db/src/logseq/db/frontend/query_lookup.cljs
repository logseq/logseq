(ns logseq.db.frontend.query-lookup
  "Rewrite Datalog patterns whose entity is already bound into per-entity
  index lookups. DataScript only substitutes uniquely-bound constants, so
  `[?e ?a ?v]` inside or-join/not-join becomes a full-graph scan when `?e`/`?a`
  have multiple outer tuples. See logseq/db-test#1645."
  (:require [datascript.core :as d]
            [logseq.db.frontend.datalog :as datalog-util]))

(def lookup-var
  "Bound via :in so or-join/not-join limit-context keeps the lookup fn."
  '?__logseq-bound-lookup)

(def ^:private ign-prefix "?__logseq-ign-")

(def ^:private *ign-id (atom 0))

(defn- free-var?
  [sym]
  (and (symbol? sym)
       (= \? (first (name sym)))))

(defn- src-var?
  [sym]
  (and (symbol? sym)
       (= \$ (first (name sym)))))

(defn- ign-var
  []
  (symbol (str ign-prefix (swap! *ign-id inc))))

(defn- coll-bind
  [out]
  [out '...])

(defn- entity-id
  [db e]
  (when (some? e)
    (if (number? e) e (:db/id (d/entity db e)))))

(defn- lookup-ref?
  [v]
  (and (sequential? v) (= 2 (count v))))

(defn- resolve-v
  "Match DataScript pattern lookup: resolve idents and lookup refs on ref attrs."
  [db a v]
  (if (and (keyword? a)
           (= :db.type/ref (get-in (:schema db) [a :db/valueType]))
           (or (keyword? v) (lookup-ref? v)))
    (or (:db/id (d/entity db v)) v)
    v))

(defn- datom-vs
  [datoms]
  (when (seq datoms)
    (mapv :v datoms)))

(defn bound-eav-lookup
  "Return values for bound entity `e` and optional attr `a`.
  With `a`, returns `[v ...]`. With `a` and `v`, returns matching values after
  resolving idents on ref attributes. Without `a`, returns `[[a v] ...]`."
  ([db e]
   (when-let [eid (entity-id db e)]
     (let [datoms (d/datoms db :eavt eid)]
       (when (seq datoms)
         (mapv (fn [datom] [(:a datom) (:v datom)]) datoms)))))
  ([db e a]
   (when-let [eid (entity-id db e)]
     (datom-vs (d/datoms db :eavt eid a))))
  ([db e a v]
   (when-let [eid (entity-id db e)]
     (datom-vs (d/datoms db :eavt eid a (resolve-v db a v))))))

(defn- with-lookup-var
  [vars]
  (let [vars' (vec vars)]
    (if (some #{lookup-var} vars')
      vars'
      (conj vars' lookup-var))))

(defn- or-join-vars
  [vars]
  (if (and (seq vars) (vector? (first vars)))
    (into [(with-lookup-var (first vars))] (rest vars))
    (with-lookup-var vars)))

(defn- in-bound-vars
  [in]
  (into #{lookup-var} (filter free-var? in)))

(defn- parse-pattern
  [clause]
  (let [src? (src-var? (first clause))
        parts (vec (if src? (rest clause) clause))]
    {:src (if src? (first clause) (symbol "$"))
     :e (nth parts 0 nil)
     :a (nth parts 1 nil)
     :v (nth parts 2 nil)
     :n (count parts)}))

(defn- literal-attr?
  [a]
  (or (keyword? a) (string? a)))

(defn- attr-var-bound?
  [a bound]
  (and (free-var? a) (contains? bound a)))

(defn- value-clauses
  "Bind a new value var, or pass an already-bound/constant v into the lookup
  so DataScript does not overwrite the existing column."
  [src e a v bound]
  (cond
    (or (nil? v) (= '_ v))
    [[(list lookup-var src e a) (coll-bind (ign-var))]]

    (and (free-var? v) (not (contains? bound v)))
    [[(list lookup-var src e a) (coll-bind v)]]

    :else
    [[(list lookup-var src e a v) (coll-bind (ign-var))]]))

(defn- pair-clauses
  [src e a v bound]
  (let [a' (if (or (nil? a) (= '_ a)) (ign-var) a)
        v-new? (and (free-var? v) (not (contains? bound v)))
        v-ign? (or (nil? v) (= '_ v))]
    (if (or v-new? v-ign?)
      [[(list lookup-var src e) (coll-bind [a' (if v-ign? (ign-var) v)])]]
      (let [tmp (ign-var)]
        [[(list lookup-var src e) (coll-bind [a' tmp])]
         [(list '= tmp v)]]))))

(defn- rewrite-pattern
  [clause bound]
  (let [{:keys [src e a v n]} (parse-pattern clause)]
    (if (or (> n 3)
            (not (and (free-var? e) (contains? bound e))))
      [clause]
      (if (or (literal-attr? a) (attr-var-bound? a bound))
        (value-clauses src e a v bound)
        (pair-clauses src e a v bound)))))

(defn- data-pattern?
  [clause]
  (and (vector? clause)
       (not (list? (first clause)))))

(defn- wrap-branch
  [clauses]
  (if (= 1 (count clauses))
    (first clauses)
    (list* 'and clauses)))

(defn- pattern-bound
  [clause bound]
  (into bound (filter free-var? (flatten clause))))

(declare rewrite-clause)

(defn- rewrite-clause-seq
  [clauses bound]
  (reduce (fn [{:keys [clauses bound]} clause]
            (let [rewritten (rewrite-clause clause bound)]
              {:clauses (into clauses (:clauses rewritten))
               :bound (:bound rewritten)}))
          {:clauses [] :bound bound}
          clauses))

(defn- fn-out-vars
  [clause]
  (when (and (vector? clause)
             (list? (first clause))
             (= 2 (count clause)))
    (filter free-var? (flatten (second clause)))))

(defn- join-start-bound
  "or-join/not-join only start with join vars that are already bound outside.
  Other listed vars are bound by the branches themselves."
  [bound vars]
  (into #{lookup-var} (filter bound (filter free-var? (flatten vars)))))

(defn- rewrite-or-join
  [clause bound]
  (let [[head vars & branches] clause
        vars' (or-join-vars vars)
        start (join-start-bound bound vars')
        branches' (mapv (fn [branch]
                          (wrap-branch (:clauses (rewrite-clause branch start))))
                        branches)]
    {:clauses [(list* head vars' branches')]
     :bound (into bound (filter free-var? (flatten vars')))}))

(defn- rewrite-or
  [clause bound]
  (let [[head & branches] clause
        branches' (mapv (fn [branch]
                          (wrap-branch (:clauses (rewrite-clause branch bound))))
                        branches)
        branch-vars (into #{} (mapcat #(filter free-var? (flatten %))) branches)]
    {:clauses [(list* head branches')]
     :bound (into bound branch-vars)}))

(defn- rewrite-and
  [clause bound]
  (let [inner (rewrite-clause-seq (rest clause) bound)]
    {:clauses [(list* 'and (:clauses inner))]
     :bound (:bound inner)}))

(defn- rewrite-not-join
  [clause bound]
  (let [[head vars & clauses] clause
        vars' (with-lookup-var vars)
        inner (rewrite-clause-seq clauses (join-start-bound bound vars'))]
    {:clauses [(list* head vars' (:clauses inner))]
     :bound bound}))

(defn- rewrite-not
  [clause bound]
  (let [inner (rewrite-clause-seq (rest clause) bound)]
    {:clauses [(list* 'not (:clauses inner))]
     :bound bound}))

(defn- rewrite-clause
  [clause bound]
  (cond
    (data-pattern? clause)
    {:clauses (rewrite-pattern clause bound)
     :bound (pattern-bound clause bound)}

    (list? clause)
    (case (first clause)
      or-join (rewrite-or-join clause bound)
      or (rewrite-or clause bound)
      and (rewrite-and clause bound)
      not-join (rewrite-not-join clause bound)
      not (rewrite-not clause bound)
      {:clauses [clause]
       :bound (into bound (filter free-var? (flatten clause)))})

    (and (vector? clause) (list? (first clause)))
    {:clauses [clause]
     :bound (into bound (fn-out-vars clause))}

    :else
    {:clauses [clause]
     :bound bound}))

(def ^:private query-section-order
  [:find :keys :syms :strs :in :with :where])

(defn- query->map
  [query]
  (if (map? query)
    query
    (datalog-util/query-vec->map query)))

(defn- map->query
  [query-m as-map?]
  (if as-map?
    query-m
    (into []
          (mapcat (fn [k]
                    (when-let [v (get query-m k)]
                      (cons k v))))
          query-section-order)))

(defn rewrite-query
  "Return a query that uses per-entity lookups for bound entity patterns.
  Always adds lookup-var at the end of :in."
  [query]
  (let [as-map? (map? query)
        query-m (query->map query)
        in (vec (or (:in query-m) [(symbol "$")]))
        in' (if (some #{lookup-var} in) in (conj in lookup-var))
        rewritten (rewrite-clause-seq (:where query-m) (in-bound-vars in'))]
    (map->query (assoc query-m
                       :in in'
                       :where (:clauses rewritten))
                as-map?)))

(defn q
  "d/q wrapper that avoids full-graph scans for bound-entity attribute patterns."
  [query & args]
  (apply d/q (rewrite-query query) (concat args [bound-eav-lookup])))
