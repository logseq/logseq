(ns frontend.util.ref
  "Reference-related util fns"
  (:require [clojure.string :as string]
            [logseq.common.util :as common-util]
            [logseq.common.util.page-ref :as page-ref]))

(defn ->block-ref
  [id]
  (page-ref/->page-ref id))

(def ->page-ref page-ref/->page-ref)

(defn normalize-lookup
  [uuid-or-title]
  (if (string? uuid-or-title)
    (let [title (string/trim uuid-or-title)]
      (if (common-util/uuid-string? title)
        (parse-uuid title)
        title))
    uuid-or-title))

(defn referenced-block
  [block uuid-or-title]
  (let [lookup-name (when (string? uuid-or-title)
                      (string/lower-case uuid-or-title))]
    (some (fn [reference]
            (when (or (= uuid-or-title (:block/uuid reference))
                      (and lookup-name
                           (or (= lookup-name (:block/name reference))
                               (= lookup-name
                                  (some-> (:block/title reference)
                                          string/lower-case)))))
              reference))
          (:block/refs block))))
