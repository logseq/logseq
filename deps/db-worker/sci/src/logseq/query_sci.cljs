(ns logseq.query-sci
  (:require [clojure.string :as str]
            [cognitect.transit :as transit]
            [sci.core :as sci]))

(deftype Entity [eid lookup]
  ILookup
  (-lookup [this k] (-lookup this k nil))
  (-lookup [_ k default]
    (let [v (cond
              (= :db/id k) eid
              (keyword? k) (lookup eid (subs (str k) 1))
              (string? k) (lookup eid k))]
      (if (nil? v) default v)))
  IFn
  (-invoke [this k] (-lookup this k))
  (-invoke [this k default] (-lookup this k default))
  IEquiv
  (-equiv [_ other] (and (instance? Entity other) (= eid (.-eid other))))
  IComparable
  (-compare [_ other]
    (if (instance? Entity other)
      (compare eid (.-eid other))
      (throw (js/Error. "Cannot compare an entity with a non-entity"))))
  IHash
  (-hash [_] (hash eid)))

;; Entity IDs stay distinct from numbers, but an entity can be compared
;; with its :db/ident keyword in either operand position.
(defn- query-equal?
  ([_] true)
  ([x y]
   (cond
     (and (instance? Entity x) (keyword? y)) (= (:db/ident x) y)
     (and (keyword? x) (instance? Entity y)) (= x (:db/ident y))
     :else (= x y)))
  ([x y & more]
   (and (query-equal? x y) (apply query-equal? y more))))

(defn- read-input [payload lookup]
  (let [reader (transit/reader :json)
        attr (memoize (fn [eid k] (transit/read reader (lookup eid k))))
        entity (fn [id] (Entity. id attr))]
    (transit/read (transit/reader :json {:handlers {"datascript/Entity" entity}}) payload)))

;; SCI interrupts cover interpreted calls and loops. Lazy built-ins also
;; need a bound when consumed by core functions or the Transit writer.
(defn- bounded [check! xs]
  (map (fn [v] (check!) v) xs))

(defn- write-result [result check!]
  (let [writer (transit/writer :json
                 {:handlers {Entity (transit/write-handler (constantly "datascript/Entity")
                                                           #(.-eid %))}
                  :transform (fn [v]
                               (if (and (sequential? v) (not (vector? v)))
                                 (let [items (vec (bounded check! v))]
                                   (if (and (list? v) (not (identical? v result)))
                                     (transit/tagged-value "list" items)
                                     items))
                                 v))})]
    (transit/write writer result)))

;; With captures re-find returns a vector. Use the complete match and
;; restart on each suffix so anchored patterns keep their semantics.
(defn- split-limited [check! s re limit]
  (loop [remaining s parts []]
    (if (= (inc (count parts)) limit)
      (conj parts remaining)
      (do
        (check!)
        (set! (.-lastIndex re) 0)
        (if-let [match (.exec re remaining)]
          (let [i (.-index match)]
            (recur (subs remaining (+ i (count (aget match 0))))
                   (conj parts (subs remaining 0 i))))
          (conj parts remaining))))))

;; JavaScript split without the Unicode flag can cut a surrogate pair.
(defn- split
  ([check! s re] (split check! s re 0))
  ([check! s re limit]
   (cond
     (= "" re) (vec (js/Array.from s))

     (and (regexp? re) (= "(?:)" (.-source re)))
     (let [chars (vec (js/Array.from s))]
       (cond
         (= limit 1) [s]
         (and (> limit 1) (< limit (+ 2 (count chars))))
         (let [n (- limit 2)]
           (conj (into [""] (subvec chars 0 n)) (str/join (subvec chars n))))
         (not (zero? limit)) (conj (into [""] chars) "")
         :else (into [""] chars)))

     (regexp? re)
     (let [pattern (if (.-unicode re) re (js/RegExp. (.-source re) (str (.-flags re) "u")))]
       (if (pos? limit)
         (split-limited check! s pattern limit)
         (str/split s pattern limit)))

     :else (str/split s re limit))))

(defn- property-accessor [rows k]
  (let [value #(get-in % [:block/properties k])
        default (when (some (comp integer? value) rows) 0)]
    (fn [row]
      (let [v (value row)
            n (js/parseFloat v)]
        (if (js/isNaN n) (or v default) n)))))

;; In {{function}}, keywords in expressions stand for property accessors.
;; Literal keys in map and set results keep their original meaning.
(defn- normalize [form]
  (letfn [(item [x] (if (keyword? x) x (normalize x)))]
    (cond
      (keyword? form) (list 'property form)
      (and (seq? form) (= 2 (count form)) (keyword? (second form))
           (#{'sum 'average 'min 'max 'count} (first form)))
      (let [[op k] form
            values (list 'map (normalize k) 'result)]
        (if (#{'min 'max} op) (list 'apply op values) (list op values)))
      (seq? form) (apply list (map normalize form))
      (vector? form) (mapv normalize form)
      (map? form) (into {} (map (fn [[k v]] [(item k) (item v)])) form)
      (set? form) (into #{} (map item) form)
      :else form)))

(defn- run-query [payload lookup]
  (let [[kind source rows] (read-input payload lookup)
        remaining (volatile! 100000)
        check! #(when (neg? (vswap! remaining dec))
                  (throw (js/Error. "Query function exceeded its evaluation budget")))
        guard (fn [f] (fn [& args] (bounded check! (apply f args))))
        user (when (= kind :macro)
               {'result rows
                'property (memoize (partial property-accessor rows))
                'sum #(apply + %)
                'average #(/ (reduce + %) (count %))})
        ctx (sci/init {:interrupt-fn check!
                       :ns-aliases {'string 'clojure.string}
                       :namespaces {'clojure.string {'split (partial split check!)}
                                    'clojure.core {'= query-equal?
                                                   'not= (complement query-equal?)
                                                   'range (guard range)
                                                   'repeat (guard repeat)
                                                   'repeatedly (guard repeatedly)
                                                   'iterate (guard iterate)
                                                   'cycle (guard cycle)}
                                    'user user}})
        result (case kind
                 :macro (sci/eval-form ctx (normalize (sci/parse-string ctx source)))
                 :transform (let [f (sci/eval-string* ctx source)]
                              (when-not (fn? f)
                                (throw (js/Error. "Query result transform is not a function")))
                              (f rows)))]
    (write-result result check!)))

(defn- evaluate [payload lookup]
  (try
    (run-query payload lookup)
    (catch :default e
      (throw (js/Error. (or (ex-message e) (pr-str (ex-cause e))))))))

(if (exists? js/module)
  (aset js/module.exports "evaluate" evaluate)
  (aset js/globalThis "logseqSci" evaluate))
