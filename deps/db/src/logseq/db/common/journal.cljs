(ns logseq.db.common.journal
  "Journal title and name updates for configured title formats."
  (:require [datascript.core :as d]
            [logseq.common.util :as common-util]
            [logseq.common.util.date-time :as date-time-util]
            [logseq.db.frontend.entity-util :as entity-util]))

(defn- title-format
  "Current journal title-format, falling back to the default formatter."
  [db]
  (or (:logseq.property.journal/title-format (d/entity db :logseq.class/Journal))
      date-time-util/default-journal-title-formatter))

(defn title-format-values
  "Return formatted journal titles and normalized names, optionally scoped to ids."
  [db & [journal-ids]]
  (let [formatter (title-format db)]
    (into {}
          (keep (fn [{:keys [e v]}]
                  (when (and (or (nil? journal-ids) (contains? journal-ids e))
                             (entity-util/journal? (d/entity db e)))
                    (let [title (date-time-util/int->journal-title v formatter)]
                      [e {:block/title title
                          :block/name (common-util/page-name-sanity-lc title)}]))))
          (d/datoms db :avet :block/journal-day))))

(defn title-format-tx
  "Generate changed journal title and name datoms, optionally scoped to ids."
  [db & [journal-ids]]
  (mapcat (fn [[e attrs]]
            (keep (fn [[attr value]]
                    (when (not= value (:v (first (d/datoms db :eavt e attr))))
                      [:db/add e attr value]))
                  attrs))
          (title-format-values db journal-ids)))
