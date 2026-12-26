(ns logseq.db.frontend.validate
  "Validate frontend db for DB graphs"
  (:require [clojure.pprint :as pprint]
            [datascript.core :as d]
            [logseq.db.frontend.malli-schema :as db-malli-schema]
            [logseq.db.frontend.property :as db-property]
            [malli.core :as m]
            [malli.error :as me]
            [malli.util :as mu]))

(def ^:private db-schema-validator (delay (m/validator db-malli-schema/DB)))
(def ^:private db-schema-explainer (delay (m/explainer db-malli-schema/DB)))
(def ^:private closed-db-schema (delay (mu/closed-schema db-malli-schema/DB)))
(def ^:private closed-db-schema-validator (delay (m/validator @closed-db-schema)))
(def ^:private closed-db-schema-explainer (delay (m/explainer @closed-db-schema)))

(defn get-schema-validator
  [closed-schema?]
  @(if closed-schema? closed-db-schema-validator db-schema-validator))

(defn get-schema-explainer
  [closed-schema?]
  @(if closed-schema? closed-db-schema-explainer db-schema-explainer))

(def ^:private bookkeeping-attrs
  #{:block/created-at :block/updated-at})

(defn- changed-entity-ids
  "Entities with a semantic change in tx-data. An entity whose only changed
  attrs are bookkeeping timestamps didn't change semantically — validating it
  would let latent invalid state block unrelated writes (e.g. every tx that
  stamps :block/updated-at). Touches that leave a timestamp missing or
  non-integer still count."
  [db-after tx-data]
  (->> (group-by :e tx-data)
       (keep (fn [[e datoms]]
               (when (or (some #(not (contains? bookkeeping-attrs (:a %)))
                               datoms)
                         (some #(not (int? (get (d/entity db-after e) (:a %))))
                               datoms))
                 e)))))

(defn validate-tx-report
  "Validates the datascript tx-report for entities that have changed. Returns
  boolean indicating if db is valid"
  [{:keys [db-after tx-data tx-meta]} {:keys [closed-schema?]}]
  (binding [db-malli-schema/*skip-strict-url-validate?* true]
    (let [changed-ids (changed-entity-ids db-after tx-data)
          tx-datoms (mapcat (fn [id]
                              (d/datoms db-after :eavt id))
                            changed-ids)
          ent-maps* (map (fn [[db-id m]]
                         ;; Add :db/id for debugging
                           (assoc m :db/id db-id))
                         (db-malli-schema/datoms->entity-maps tx-datoms {:entity-fn #(d/entity db-after %)}))
          ent-maps (db-malli-schema/update-properties-in-ents db-after ent-maps*)
          validator (get-schema-validator closed-schema?)]
      (binding [db-malli-schema/*db-for-validate-fns* db-after]
        (let [invalid-ent-maps (remove
                                ;; remove :db/id as it adds needless declarations to schema
                                 #(validator [(dissoc % :db/id)])
                                 ent-maps)
              schema-errors
              (when (seq invalid-ent-maps)
                (prn "Invalid datascript entities detected amongst changed entity ids:" changed-ids :tx-meta tx-meta)
                (let [explainer (get-schema-explainer closed-schema?)]
                  (doall
                   (map
                    (fn [m]
                      (let [m' (update m :block/properties (fn [properties]
                                                             (map (fn [[p v]]
                                                                    [(:db/ident p) v])
                                                                  properties)))
                            data {:entity-map m'
                                  :errors (me/humanize (explainer [(dissoc m :db/id)]))}]
                        (try
                          (pprint/pprint data)
                          (catch :default _e
                            (prn data)))
                        data))
                    invalid-ent-maps))))
              errors (->> schema-errors
                          (remove nil?)
                          vec)]
          (if (seq errors)
            [false errors]
            [true nil]))))))

(defn- group-errors-by-entity
  "Groups malli errors by entities. db is used for providing more debugging info"
  [db ent-maps errors]
  (assert (vector? ent-maps) "Must be a vec for grouping to work")
  (->> errors
       (group-by #(-> % :in first))
       (map (fn [[idx errors']]
              (let [ent (get ent-maps idx)]
                {:entity (cond-> ent
                           ;; Provide additional page info for debugging
                           (:block/page ent)
                           (update :block/page
                                   (fn [id]
                                     (let [page-ent (d/entity db id)]
                                       (cond-> (select-keys page-ent [:block/name :db/id :block/created-at])
                                         (:block/tags page-ent)
                                         (assoc :block/tags (mapv :db/ident (:block/tags page-ent))))))))
                 :dispatch-key (->> (dissoc ent :db/id) (db-malli-schema/entity-dispatch-key db))
                 :errors errors'})))))

(defn validate-db
  "Validates all the entities of the given db using :eavt datoms. Returns a map
  with info about db being validated. If there are errors, they are placed on
  :errors and grouped by entity"
  [db]
  (let [datoms (d/datoms db :eavt)
        ent-maps* (db-malli-schema/datoms->entities datoms)
        ent-maps (mapv
                  ;; Remove some UI interactions adding this e.g. import
                  #(dissoc % :block.temp/load-status :block.temp/has-children?)
                  (db-malli-schema/update-properties-in-ents db ent-maps*))
        errors (binding [db-malli-schema/*db-for-validate-fns* db]
                 (:errors ((get-schema-explainer true)
                           (map (fn [e] (dissoc e :db/id)) ent-maps))))]
    (cond-> {:datom-count (count datoms)
             :entities ent-maps*}
      (some? errors)
      (assoc :errors (map #(update % :errors (fn [errs] (me/humanize {:errors errs})))
                          (group-errors-by-entity db ent-maps errors))))))

(defn graph-counts
  "Calculates graph-wide counts given a graph's db and its entities from :eavt datoms"
  [db entities]
  (let [classes-count (count (d/datoms db :avet :block/tags :logseq.class/Tag))
        properties-count (count (d/datoms db :avet :block/tags :logseq.class/Property))]
    {:entities (count entities)
     :pages (count (filter :block/name entities))
     ;; Nodes that aren't pages
     :blocks (count (filter :block/page entities))
     :classes classes-count
     :properties properties-count
     ;; Objects that aren't classes or properties
     :objects (- (count (d/datoms db :avet :block/tags)) classes-count properties-count)
     :property-pairs (count (mapcat #(-> % db-property/properties (dissoc :block/tags)) entities))}))

(defn- entity-datoms
  [db entity-ids]
  (into [] (mapcat #(d/datoms db :eavt %)) entity-ids))

(defn validate-local-db!
  "Validates a local (non-RTC) DB like validate-db! but with default behavior,
  options and logging specific to a local DB. Used by CLI, importer and tests.
   When :entity-ids is provided, only those entities are validated."
  [db & {:keys [db-name open-schema verbose entity-ids]}]
  (let [datoms (if entity-ids
                 (entity-datoms db entity-ids)
                 (d/datoms db :eavt))
        ent-maps* (mapv (fn [[db-id m]]
                          (assoc m :db/id db-id))
                        (db-malli-schema/datoms->entity-maps datoms {:entity-fn #(d/entity db %)}))
        _ (when verbose
            (println "Read graph" (str db-name " with counts: "
                                       (pr-str (assoc (graph-counts db ent-maps*)
                                                      :datoms (count datoms))))))
        ent-maps (mapv
                  ;; Remove some UI interactions adding this e.g. import
                  #(dissoc % :block.temp/load-status :block.temp/has-children?)
                  (db-malli-schema/update-properties-in-ents db ent-maps*))
        explainer (get-schema-explainer (not open-schema))]
    (when-let [explanation (binding [db-malli-schema/*db-for-validate-fns* db
                                     db-malli-schema/*closed-values-validate?* true]
                             (->> (map (fn [e] (dissoc e :db/id)) ent-maps) explainer not-empty))]
      (let [ent-errors
            (->> (group-errors-by-entity db ent-maps (:errors explanation))
                 (map #(update % :errors
                               (fn [errs]
                                 ;; errs looks like: {178 {:logseq.property/hide? ["disallowed key"]}}
                                 ;; map is indexed by :in which is unused since all errors are for the same map
                                 (->> (me/humanize {:errors errs})
                                      vals
                                      (apply merge-with into))))))]
        {:errors ent-errors}))))
