(ns logseq.outliner.template
  "Template with variables"
  (:require [clojure.string :as string]
            [logseq.common.util.date-time :as date-time-util]
            [logseq.common.util.page-ref :as page-ref]
            [logseq.db :as ldb]))

(def ^:private template-re #"<%([^%].*?)%>")

(defn- current-time
  []
  (let [d (js/Date.)
        locale (some-> js/globalThis (aget "navigator") (aget "language"))]
    (.toLocaleTimeString d locale (clj->js {:hour "2-digit"
                                            :minute "2-digit"
                                            :hourCycle "h23"}))))

(defn- journal-variable-offset
  [variable]
  (case variable
    "today" 0
    "yesterday" -1
    "tomorrow" 1
    (when-let [[_ days] (re-matches #"in\s+([0-9]{1,6})\s+days?" variable)]
      (parse-long days))))

(defn- journal-page-or-title
  [db day]
  (or (ldb/get-journal-page-by-day db day) (str day)))

(defn- target-page
  [target]
  (cond
    (ldb/page? target)
    target

    :else
    (:block/page target)))

(defn- page-ref-for
  [page-or-title]
  (page-ref/->page-ref
   (if-let [page-uuid (:block/uuid page-or-title)]
     page-uuid
     page-or-title)))

(defn- dynamic-template-matches
  [content]
  (when (string? content)
    (map (comp string/lower-case string/trim second)
         (re-seq template-re content))))

(defn- block-template-contents
  [block]
  (concat
   [(:block/title block) (:block/raw-title block)]
   (when (map? (:block/properties-text-values block))
     (vals (:block/properties-text-values block)))))

(defn dynamic-template-journal-days
  [blocks]
  (let [today (date-time-util/ms->journal-day (js/Date.))]
    (->> blocks
         (mapcat block-template-contents)
         (mapcat dynamic-template-matches)
         (keep journal-variable-offset)
         distinct
         (mapv #(date-time-util/journal-day-plus today %)))))

(defn- variable-rules
  [db target]
  (let [today (date-time-util/ms->journal-day (js/Date.))
        time-str (current-time)]
    (fn [variable]
      (case variable
        "time" time-str
        "current page" (page-ref-for (or (target-page target) (journal-page-or-title db today)))
        (when-some [offset (journal-variable-offset variable)]
          (page-ref-for (journal-page-or-title db (date-time-util/journal-day-plus today offset))))))))

(defn- resolve-string
  [content rules]
  (string/replace content template-re
                  (fn [[_ match]]
                    (let [variable (string/trim match)]
                      (or (rules (string/lower-case variable)) variable)))))

(defn- normalize-block
  [block]
  (cond-> (into {} block)
    (:db/id block)
    (assoc :db/id (:db/id block))))

(defn- resolve-field
  [value rules]
  (if (string? value)
    (resolve-string value rules)
    value))

(defn- resolve-properties-text-values
  [value rules]
  (if (map? value)
    (reduce-kv (fn [m k v]
                 (assoc m k (resolve-field v rules)))
               {}
               value)
    value))

(defn- resolve-block
  [block rules]
  (cond-> block
    (contains? block :block/title)
    (update :block/title resolve-field rules)

    (contains? block :block/raw-title)
    (update :block/raw-title resolve-field rules)

    (contains? block :block/properties-text-values)
    (update :block/properties-text-values resolve-properties-text-values rules)))

(defn resolve-dynamic-template-blocks
  [db target blocks]
  (let [rules (variable-rules db target)]
    (mapv (fn [block]
            (-> block
                normalize-block
                (resolve-block rules)))
          blocks)))
