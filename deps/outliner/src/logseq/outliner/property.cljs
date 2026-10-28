(ns logseq.outliner.property
  "Property related operations"
  (:require [clojure.set :as set]
            [clojure.string :as string]
            [datascript.core :as d]
            [datascript.impl.entity :as de]
            [logseq.common.util :as common-util]
            [logseq.db :as ldb]
            [logseq.db.common.entity-plus :as entity-plus]
            [logseq.db.common.order :as db-order]
            [logseq.db.frontend.class :as db-class]
            [logseq.db.frontend.db-ident :as db-ident]
            [logseq.db.frontend.entity-util :as entity-util]
            [logseq.db.frontend.malli-schema :as db-malli-schema]
            [logseq.db.frontend.property :as db-property]
            [logseq.db.frontend.property.build :as db-property-build]
            [logseq.db.frontend.property.type :as db-property-type]
            [logseq.db.frontend.schema :as db-schema]
            [logseq.db.sqlite.util :as sqlite-util]
            [logseq.outliner.core :as outliner-core]
            [logseq.outliner.page :as outliner-page]
            [logseq.outliner.validate :as outliner-validate]
            [malli.core :as m]
            [malli.error :as me]
            [malli.util :as mu]))

(defn- throw-error-if-read-only-property
  [property-ident]
  (when (db-property/read-only-properties property-ident)
    (throw (ex-info "Read-only property value shouldn't be edited"
                    {:property property-ident}))))

(defn- db-ident->eid
  [db db-ident]
  (assert (qualified-keyword? db-ident))
  (let [id (:db/id (d/entity db db-ident))]
    (when-not id
      (throw (ex-info "Wrong property db/ident" {:db-ident db-ident})))
    id))

(defonce ^:private built-in-class-property->properties
  (->>
   (mapcat
    (fn [[class-ident {:keys [properties]}]]
      (map
       (fn [property] [class-ident property])
       (cons :block/tags (keys properties))))
    db-class/built-in-classes)
   (concat
    (mapcat
     (fn [[property-ident {:keys [properties]}]]
       (map
        (fn [property] [property-ident property])
        (cons :block/tags (keys properties))))
     db-property/built-in-properties))
   set))

(defn- throw-error-if-deleting-protected-property
  [entity-idents property-ident]
  (when (some #(built-in-class-property->properties [% property-ident]) entity-idents)
    (throw (ex-info "Property is protected and can't be deleted"
                    {:type :notification
                     :payload {:type :error
                               :message "Property is protected and can't be deleted."
                               :i18n-key :property.validation/protected
                               :entity-idents entity-idents
                               :property property-ident}}))))

(defn- throw-error-if-removing-private-tag
  [entities]
  (when-let [private-tags
             (seq (set/intersection (set (mapcat #(map :db/ident (:block/tags %)) entities))
                                    ldb/private-tags))]
    (throw (ex-info "Can't remove private tags"
                    {:type :notification
                     :payload {:message (str "Can't remove private tags: " (string/join ", " private-tags) ".")
                               :i18n-key :class.validation/cant-remove-private-tags
                               :i18n-args [(string/join ", " private-tags)]
                               :type :error}
                     :property-id :block/tags}))))

(defn- throw-error-if-deleting-required-property
  [property-ident]
  (when (contains? db-malli-schema/required-properties property-ident)
    (throw (ex-info "Can't remove required property"
                    {:type :notification
                     :payload {:message "Can't remove required property."
                               :i18n-key :property.validation/cant-remove-required
                               :type :error}
                     :property-id property-ident}))))

(declare get-block-classes-properties)

(defn- validate-batch-deletion-of-property
  "Validates that the given property can be batch deleted from multiple nodes"
  [entities property-ident]
  (throw-error-if-deleting-protected-property (map :db/ident entities) property-ident)
  (when (= :block/tags property-ident) (throw-error-if-removing-private-tag entities))
  (outliner-validate/disallow-editing-private-built-in-nodes entities)
  (throw-error-if-deleting-required-property property-ident))

(defn- block-classes-provide-property?
  [db block property-id]
  (->> (:classes-properties (get-block-classes-properties db (:db/id block)))
       (some #(= property-id (:db/ident %)))
       boolean))

(defn- should-add-task-tag-for-property?
  "Add #Task when setting status/scheduled/deadline unless a class already
  provides that property. Pages are not special-cased: #Page does not provide
  task properties, so a plain page still gets #Task, while a page tagged with a
  Task child class does not."
  [conn block property-id]
  (and (contains? #{:logseq.property/status :logseq.property/scheduled :logseq.property/deadline} property-id)
       (or (empty? (:block/tags block))
           (not (block-classes-provide-property? @conn block property-id)))))

(defn- class-lookup-ref?
  [value]
  ;; Class extends accepts only entity refs that can point at class blocks.
  ;; Keep this narrow to avoid per-value schema/entity lookups while parsing vectors.
  (and (vector? value)
       (= 2 (count value))
       (contains? #{:db/ident :block/uuid} (first value))))

(defn- single-entity-ref?
  [value]
  (or (de/entity? value)
      (integer? value)
      (keyword? value)
      (class-lookup-ref? value)))

(defn- ->entity-ids
  [db value]
  (letfn [(entity-id [item]
            (or (cond
                  (de/entity? item) (:db/id item)
                  (integer? item) item
                  (keyword? item) (:db/id (d/entity db item))
                  (class-lookup-ref? item) (:db/id (d/entity db item)))
                (throw (ex-info "Unsupported class extends entity reference"
                                {:value item}))))]
    (->> (cond
           (nil? value) []
           (single-entity-ref? value) [value]
           (coll? value) value
           :else [value])
         (map entity-id))))

(defn- class-ancestor-ids
  [db class-ids]
  (set (mapcat (fn [class-id]
                 (some->> (d/entity db class-id)
                          ldb/get-class-extends
                          (map :db/id)))
               class-ids)))

(defn- direct-extends-retraction-tx-data
  [class redundant-parent-ids]
  (when (and (ldb/class? class) (seq redundant-parent-ids))
    (keep (fn [parent]
            (when (contains? redundant-parent-ids (:db/id parent))
              [:db/retract (:db/id class) :logseq.property.class/extends (:db/id parent)]))
          (:logseq.property.class/extends class))))

(defn- canonical-extends-ids
  [db value]
  (let [parent-ids (vec (->entity-ids db value))]
    (remove (class-ancestor-ids db parent-ids) parent-ids)))

(defn- normalize-extends-value
  [db value]
  (let [ids (vec (canonical-extends-ids db value))]
    (if (single-entity-ref? value)
      (first ids)
      ids)))

(defn- ignore-root-extends-add?
  "Returns true when adding a normalized Root ref would create a redundant parent."
  [db block property-id value]
  (and (= property-id :logseq.property.class/extends)
       (integer? value)
       (= :logseq.class/Root (:db/ident (d/entity db value)))
       (some #(not= :logseq.class/Root (:db/ident %))
             (:logseq.property.class/extends block))))

(defn- redundant-extends-retraction-tx-data
  [db class value]
  (let [parent-ids (set (->entity-ids db value))
        ancestor-ids (class-ancestor-ids db parent-ids)
        inherited-parent-ids (set/union parent-ids ancestor-ids)]
    (concat
     (direct-extends-retraction-tx-data class ancestor-ids)
     (mapcat #(direct-extends-retraction-tx-data (d/entity db %) inherited-parent-ids)
             (db-class/get-structured-children db (:db/id class))))))

(defn- replaces-property-values?
  [many? value]
  (or (not many?) (sequential? value)))

(defn- build-normalized-property-value-tx-data
  "Builds property transactions. Extends refs in `value` must be normalized."
  [conn block property-id value]
  (when (and (some? value)
             (not (ignore-root-extends-add? @conn block property-id value)))
    (let [old-value (get block property-id)
          property (d/entity @conn property-id)
          multiple-values? (= :db.cardinality/many (:db/cardinality property))
          retract-multiple-values? (and multiple-values? (replaces-property-values? multiple-values? value))
          multiple-values-empty? (and multiple-values? (coll? old-value)
                                      (some #(= :logseq.property/empty-placeholder (:db/ident %)) old-value))
          extends? (= property-id :logseq.property.class/extends)
          tx-value (if (and extends? (coll? value))
                     (set value)
                     value)
          update-block-tx (cond-> (outliner-core/block-with-updated-at {:db/id (:db/id block)})
                            true
                            (assoc property-id tx-value)
                            (should-add-task-tag-for-property? conn block property-id)
                            (assoc :block/tags :logseq.class/Task)
                            (= :logseq.property/template-applied-to property-id)
                            (assoc :block/tags :logseq.class/Template))]
      (cond-> []
        multiple-values-empty?
        (conj [:db/retract (:db/id update-block-tx) property-id :logseq.property/empty-placeholder])
        retract-multiple-values?
        (conj [:db/retract (:db/id update-block-tx) property-id])
        extends?
        (into (redundant-extends-retraction-tx-data @conn block value))
        true
        (conj update-block-tx)))))

(defn- build-property-value-tx-data
  [conn block property-id value]
  (build-normalized-property-value-tx-data
   conn block property-id
   (if (and (= property-id :logseq.property.class/extends) (some? value))
     (normalize-extends-value @conn value)
     value)))

(defn- get-property-value-schema
  "Gets a malli schema to validate the property value for the given property type and builds
   it with additional args like datascript db"
  [db property-type property & {:keys [new-closed-value?]
                                :or {new-closed-value? false}}]
  (let [property-val-schema (or (get db-property-type/built-in-validation-schemas property-type)
                                (throw (ex-info (str "No validation for property type " (pr-str property-type)) {})))
        [schema-opts schema-fn] (if (vector? property-val-schema)
                                  (rest property-val-schema)
                                  [{} property-val-schema])]
    [:fn
     schema-opts
     (fn property-value-schema [property-val]
       (db-malli-schema/validate-property-value db schema-fn [property property-val] {:new-closed-value? new-closed-value?}))]))

(defn- fail-parse-double
  [v-str]
  (let [result (parse-double v-str)]
    (or result
        (throw (ex-info (str "Can't convert \"" v-str "\" to a number")
                        {:type :notification
                         :payload {:message (str "Can't convert \"" v-str "\" to a number.")
                                   :i18n-key :property.validation/cant-convert-to-number
                                   :i18n-args [v-str]
                                   :type :error}})))))

(defn ^:api convert-property-input-string
  [block-type property v-str]
  (let [schema-type (:logseq.property/type property)]
    (if (and (or (= :number schema-type)
                 (and (= (:db/ident property) :logseq.property/default-value)
                      (= :number block-type)))
             (string? v-str))
      (fail-parse-double v-str)
      v-str)))

(defn- resolve-update-cardinality
  [property schema]
  (let [new-type (or (:logseq.property/type schema) (:logseq.property/type property))]
    (cond
      (and new-type (not (contains? db-property-type/cardinality-property-types new-type)))
      :db.cardinality/one

      (contains? schema :db/cardinality)
      (if (#{:many :db.cardinality/many} (:db/cardinality schema))
        :db.cardinality/many
        :db.cardinality/one)

      :else
      (or (:db/cardinality property) :db.cardinality/one))))

(defn- update-datascript-schema
  "Updates property type and cardinality"
  [property schema]
  (let [new-type (:logseq.property/type schema)
        ident (:db/ident property)
        cardinality (resolve-update-cardinality property schema)
        old-type (:logseq.property/type property)
        old-ref-type? (db-property-type/user-ref-property-types old-type)
        ref-type? (db-property-type/user-ref-property-types new-type)]
    (cond-> [(cond->
              (outliner-core/block-with-updated-at
               {:db/ident ident
                :db/cardinality cardinality})
               ref-type?
               (assoc :db/valueType :db.type/ref))]
      (and new-type old-ref-type? (not ref-type?))
      (conj [:db/retract (:db/id property) :db/valueType]))))

(defn- validate-property-name-update
  [conn property property-name {:keys [e2ee?]}]
  ;; e2ee titles are ciphertext packages, not validatable page titles
  (when (and (some? property-name) (not= property-name (:block/title property))
             (not e2ee?))
    (outliner-validate/validate-page-title property-name {:node property})
    (outliner-validate/validate-page-title-characters property-name {:node property})
    (outliner-validate/validate-block-title @conn property-name property)
    (outliner-validate/validate-property-title property-name)))

(defn- throw-disallowed-many-to-one!
  []
  (throw (ex-info "Disallowed many to one conversion"
                  {:type :notification
                   :payload {:message "This property can't change from multiple values to one value because it has existing data."
                             :i18n-key :property.validation/many-to-one
                             :type :warning}})))

(defn- schema-for-update
  "Drop an unsafe many→one cardinality restore when other schema fields are
   being replayed. A cardinality-only many→one with data still throws."
  [db db-ident property schema]
  (let [many->one? (and (db-property/many? property)
                        (contains? #{:one :db.cardinality/one} (:db/cardinality schema)))
        has-values? (seq (d/datoms db :avet db-ident))]
    (if (and many->one? has-values?)
      (if (seq (dissoc schema :db/cardinality))
        (dissoc schema :db/cardinality)
        (throw-disallowed-many-to-one!))
      schema)))

(defn- update-property
  [conn db-ident property schema {:keys [property-name properties e2ee? encrypted-name] :as opts}]
  (validate-property-name-update conn property property-name opts)
  (outliner-validate/validate-editing-built-in-property property schema)
  (let [schema (schema-for-update @conn db-ident property schema)
        changed-property-attrs
        ;; Only update property if something has changed as we are updating a timestamp
        (cond-> (->> (dissoc schema :db/cardinality)
                     (keep (fn [[k v]]
                             (when-not (= (get property k) v)
                               [k v])))
                     (into {}))
          (and (some? property-name) (not= property-name (:block/title property)))
          (assoc :block/title property-name
                 :block/name (if e2ee? encrypted-name (common-util/page-name-sanity-lc property-name))))
        property-tx-data
        (cond-> []
          (seq changed-property-attrs)
          (conj (outliner-core/block-with-updated-at
                 (merge {:db/ident db-ident}
                        changed-property-attrs)))
          (and (seq schema)
               (or (not= (:logseq.property/type schema) (:logseq.property/type property))
                   (and (:db/cardinality schema) (not= (:db/cardinality schema) (keyword (name (:db/cardinality property)))))
                   (and (= :default (:logseq.property/type schema)) (not= :db.type/ref (:db/valueType property)))
                   (seq (entity-plus/lookup-kv-then-entity property :property/closed-values))))
          (concat (update-datascript-schema property schema)))
        tx-data (concat property-tx-data
                        (when (seq properties)
                          (mapcat
                           (fn [[property-id v]]
                             (build-property-value-tx-data conn property property-id v)) properties)))]
    (when (contains? changed-property-attrs :logseq.property/type)
      (when (seq (d/datoms @conn :avet db-ident))
        (throw (ex-info "Disallowed type change with existing data"
                        {:type :notification
                         :payload {:message "This property's type can't be changed because it has existing data."
                                   :type :error}})))
      ;; Closed values aren't indexed under the property's ident, so the check
      ;; above doesn't see them. Leaving them behind makes validate-db delete
      ;; every value of the property.
      (when (seq (:block/_closed-value-property property))
        (throw (ex-info "Disallowed type change with closed values"
                        {:type :notification
                         :payload {:message "This property's type can't be changed because it has closed values. Delete the closed values first."
                                   :i18n-key :property.validation/type-change-with-closed-values
                                   :type :error}}))))
    (when (seq tx-data)
      (ldb/transact! conn tx-data {:outliner-op :update-property
                                   :property-id (:db/id property)}))
    property))

(defn- validate-property-value-aux
  [schema value {:keys [many?]}]
  ;; normalize :many values since most components update them as a single value
  (let [value' (if (and many? (not (sequential? value)))
                 #{value}
                 value)]
    (me/humanize (mu/explain-data schema value'))))

(defn validate-property-value
  [db property value]
  (let [property-type (:logseq.property/type property)
        many? (= :db.cardinality/many (:db/cardinality property))
        schema (get-property-value-schema db property-type property)]
    (validate-property-value-aux schema value {:many? many?})))

(defn- validate!
  "Validates `data` against `schema`.
   Throws an ex-info with readable message if validation fails."
  [property schema value]
  (when-not (and
             (= :db.type/ref (:db/valueType property))
             (= value :logseq.property/empty-placeholder))
    (when-not (m/validate schema value)
      (let [errors (-> (m/explain schema value)
                       (me/humanize))
            error-msg (str "Property validation failed: \"" (:block/title property) "\" " (if (coll? errors) (first errors) errors))]
        (throw
         (ex-info "Schema validation failed"
                  {:type :notification
                   :payload {:message error-msg
                             :i18n-key :property.validation/invalid-value
                             :i18n-args [(:block/title property) (if (coll? errors) (first errors) errors)]
                             :type :warning}
                   :property (:db/ident property)
                   :value value
                   :errors errors}))))))

(defn- throw-error-if-invalid-property-value
  [db property value]
  (let [property-type (:logseq.property/type property)
        many? (= :db.cardinality/many (:db/cardinality property))
        schema (get-property-value-schema db property-type property)
        value' (if (and many? (not (sequential? value)))
                 #{value}
                 value)]
    (validate! property schema value')))

(defn- throw-error-if-invalid-new-property-value
  [db property value]
  (let [property-type (:logseq.property/type property)
        many? (= :db.cardinality/many (:db/cardinality property))
        schema (get-property-value-schema db property-type property :new-closed-value? true)
        value' (if (and many? (not (or (sequential? value) (set? value))))
                 #{value}
                 value)]
    (validate! property schema value')))

(defn- ->eid
  [id]
  (if (uuid? id) [:block/uuid id] id))

(defn- raw-set-block-property!
  "Adds the raw property pair (value not modified) to the given block if the property value is valid"
  [conn block property new-value]
  (throw-error-if-read-only-property (:db/ident property))
  (throw-error-if-invalid-property-value @conn property new-value)
  (let [property-id (:db/ident property)
        tx-data (build-property-value-tx-data conn block property-id new-value)]
    (ldb/transact! conn tx-data {:outliner-op :save-block})))

(defn create-property-text-block!
  "Creates a property value block for the given property and value.

  Adds it to `block-id` unless `:set-block-property?` is false."
  [conn block-id property-id value {:keys [new-block-id set-block-property?]
                                    :or {set-block-property? true}}]
  (let [property (d/entity @conn property-id)
        block (when block-id (d/entity @conn block-id))
        _ (assert (some? property) (str "Property " property-id " doesn't exist yet"))
        value' (convert-property-input-string (:logseq.property/type block)
                                              property value)
        _ (when (and (not= (:logseq.property/type property) :number)
                     (not (string? value)))
            (throw (ex-info "value should be a string" {:block-id block-id
                                                        :property-id property-id
                                                        :value value'})))
        new-value-block (cond-> (db-property-build/build-property-value-block (or block property) property value')
                          new-block-id
                          (assoc :block/uuid new-block-id))]
    (ldb/batch-transact-with-temp-conn!
     conn
     {:outliner-op :create-property-text-block}
     (fn [conn]
       (ldb/transact! conn [new-value-block] {:outliner-op :insert-blocks})
       (let [property-id (:db/ident property)]
         (when (and property-id block set-block-property?)
           (when-let [block-id (:db/id (d/entity @conn [:block/uuid (:block/uuid new-value-block)]))]
             (raw-set-block-property! conn block property block-id))))))
    (:block/uuid new-value-block)))

(defn- get-property-value-eid
  [db property-id raw-value]
  (if (= property-id :block/tags)
    (first
     (d/q '[:find [?v ...]
            :in $ ?title
            :where
            [?v :block/title ?title]
            [?v :block/tags :logseq.class/Tag]]
          db
          raw-value))
    (first
     (d/q '[:find [?v ...]
            :in $ ?property-id ?raw-value
            :where
            [?b ?property-id ?v]
            (or [?v :block/title ?raw-value]
                [?v :logseq.property/value ?raw-value])]
          db
          property-id
          raw-value))))

(defn- find-or-create-property-value
  "Find or create a property value. Only to be used with properties that have ref types"
  [conn property-id v block-id]
  (let [property (d/entity @conn property-id)
        choices (seq (entity-plus/lookup-kv-then-entity property :property/closed-values))
        default-or-url? (contains? #{:default :url} (:logseq.property/type property))]
    (cond
      choices
      (some (fn [item]
              (when (or (= (:block/title item) v)
                        (= (:logseq.property/value item) v))
                (:db/id item))) choices)

      (and default-or-url?
           ;; FIXME: remove this when :logseq.property/order-list-type updated to closed values
           (not= property-id :logseq.property/order-list-type))
      (let [_ (throw-error-if-invalid-new-property-value @conn property v)
            v-uuid (create-property-text-block! conn block-id property-id v {:set-block-property? false})]
        (:db/id (d/entity @conn [:block/uuid v-uuid])))

      :else
      (or (get-property-value-eid @conn property-id v)
          (let [v-uuid (create-property-text-block! conn nil property-id v {})]
            (:db/id (d/entity @conn [:block/uuid v-uuid])))))))

(defn- open-text-value
  "A text or URL value that can represent a label in the open picker."
  [db property-id id]
  (when (pos-int? id)
    (let [value (d/entity db id)
          property (:logseq.property/created-from-property value)
          parent-id (:db/id (:block/parent value))]
      (when (and (= property-id (:db/ident property))
                 (contains? #{:default :url} (:logseq.property/type property))
                 (not (ldb/closed-value? value))
                 parent-id)
        value))))

(defn- distinct-text-values
  [db property-id values]
  (common-util/distinct-by #(or (:block/title (open-text-value db property-id %)) %) values))

(defn- matching-text-id
  "The picker lists one id per label, but each selected node owns its copy."
  [block property-id picked]
  (when (and picked (db-property/many? (:logseq.property/created-from-property picked)))
    (some (fn [value]
            (when (and (= (:db/id block) (:db/id (:block/parent value)))
                       (= (:block/title picked) (:block/title value)))
              (:db/id value)))
          (get block property-id))))

(defn- convert-ref-property-value
  "Converts a ref property's value whether it's an integer or a string. Creates
   a property ref value for a string value if necessary"
  [conn property-id v property-type {:keys [block-id entity-id?]}]
  (let [number-property? (= property-type :number)
        picked (when (and block-id (contains? #{:default :url} property-type))
                 (open-text-value @conn property-id v))]
    (cond
      (and (qualified-keyword? v) (not= :keyword property-type))
      (db-ident->eid @conn v)

      picked
      (let [block (d/entity @conn block-id)]
        (if (= (:db/id block) (:db/id (:block/parent picked)))
          v
          (or (matching-text-id block property-id picked)
              (when (= (:db/id (:block/parent picked))
                       (:db/id (:logseq.property/created-from-property picked)))
                v)
              (find-or-create-property-value conn property-id (:block/title picked) block-id))))

      (and (coll? v)
           (every? integer? v)
           (not number-property?))
      (if (and block-id (contains? #{:default :url} property-type))
        (let [ids (distinct-text-values @conn property-id v)]
          (mapv #(convert-ref-property-value conn property-id % property-type {:block-id block-id}) ids))
        v)

      (and (integer? v)
           (or (not number-property?)
               (and (not (false? entity-id?)) (pos-int? v) ; 0 and negatives are values: d/entity throws on them
                    (= property-id (:db/ident (:logseq.property/created-from-property (d/entity @conn v)))))))
      v

      (= property-type :page)
      (let [error-data {:property-id property-id
                        :property-type property-type
                        :v v}]
        (if (or (string/blank? v) (not (string? v)))
          (throw (ex-info "Value should be non-empty string" error-data))
          (let [page (ldb/get-page @conn v)]
            (if (entity-util/page? page)
              (:db/id page)
              (let [[_ page-uuid] (outliner-page/create! conn v error-data)]
                (if-not page-uuid
                  (throw (ex-info "Failed to create page" {}))
                  (:db/id (d/entity @conn [:block/uuid page-uuid]))))))))

      :else
      ;; only value-ref-property types should call this
      (when-let [v' (if (and number-property? (string? v))
                      (parse-double v)
                      v)]
        (find-or-create-property-value conn property-id v' block-id)))))

(defn- convert-ref-property-values
  [conn property-id value property-type {:keys [many?] :as options}]
  (if-not (and many? (or (sequential? value) (set? value)))
    (convert-ref-property-value conn property-id value property-type options)
    (try
      (mapv #(convert-ref-property-value conn property-id % property-type options) value)
      (catch :default e
        (throw (ex-info "Failed to convert many property values"
                        (merge
                         {:property-id property-id
                          :property-type property-type
                          :value value
                          :many? many?
                          :value-shape (cond
                                         (vector? value) :vector
                                         (set? value) :set
                                         (sequential? value) :seq
                                         :else :single)}
                         (ex-data e))
                        e))))))

(defn- throw-error-if-self-value
  [block value ref?]
  (let [values (if (or (sequential? value) (set? value)) value [value])]
    (when (and ref?
               (some #(= % (:db/id block)) values))
      (throw (ex-info "Can't set this block itself as own property value"
                      {:type :notification
                       :payload {:message "Can't set this block itself as own property value."
                                 :i18n-key :property.validation/cant-set-self-value
                                 :type :error}})))))

(defn- remove-status!
  [conn block-ids {:keys [preserve-task-tag?]} tx-meta]
  (let [blocks (keep #(d/entity @conn (->eid %)) block-ids)
        task-properties (:logseq.property.class/properties
                         (d/entity @conn :logseq.class/Task))
        other-task-properties (disj (set (map :db/ident task-properties))
                                    :logseq.property/status)]
    (validate-batch-deletion-of-property blocks :logseq.property/status)
    (when (seq blocks)
      (let [txs (mapcat
                 (fn [block]
                   (let [status (:logseq.property/status block)
                         direct-status? (contains? (d/pull @conn
                                                           [:logseq.property/status]
                                                           (:db/id block))
                                                   :logseq.property/status)
                         empty-placeholder? (and direct-status?
                                                 (= :logseq.property/empty-placeholder
                                                    (:db/ident status)))
                         task? (some #(= :logseq.class/Task (:db/ident %))
                                     (:block/tags block))
                         status-provided? (or task?
                                              (block-classes-provide-property?
                                               @conn block :logseq.property/status))
                         remove-task? (and task?
                                           (not empty-placeholder?)
                                           (not preserve-task-tag?)
                                           (not-any? #(get block %) other-task-properties))]
                     (cond
                       empty-placeholder?
                       []

                       remove-task?
                       [[:db/retract (:db/id block) :logseq.property/status]
                        [:db/retract (:db/id block) :block/tags :logseq.class/Task]]

                       status-provided?
                       [{:db/id (:db/id block)
                         :logseq.property/status :logseq.property/empty-placeholder}]

                       direct-status?
                       [[:db/retract (:db/id block) :logseq.property/status]]

                       :else
                       [])))
                 blocks)]
        (ldb/transact! conn txs tx-meta)))))

(defn- retract-value-blocks-tx
  "Only retract leaves with no other incoming references. A text value can
  contain user notes or be the target of a different node property."
  [db values releasing-attr releasing-ids]
  (let [ref-attrs (get-in db [:rschema :db.type/ref])
        referenced? (fn [id]
                      (some (fn [attr]
                              (let [refs (d/datoms db :avet attr id)]
                                (if (= attr releasing-attr)
                                  (some #(not (contains? releasing-ids (:e %))) refs)
                                  (seq refs))))
                            ref-attrs))]
    (keep (fn [value]
            (let [id (:db/id value)]
              ;; A node property's wrapper stores its target UUID as its title.
              (when-not (or (referenced? id)
                            (some #(= :node (:logseq.property/type
                                             (:logseq.property/created-from-property (d/entity db (:e %)))))
                                  (d/datoms db :avet :block/title (str (:block/uuid value)))))
                [:db/retractEntity id])))
          values)))

(defn- released-value-blocks-tx
  "Tx data deleting the text value blocks of `property` among `value-ids` that
  no node outside `releasing-ids` holds, once those nodes stop holding them.
  Closed values, pages, the property's default value and values a property
  history record holds are kept."
  [db property value-ids releasing-ids]
  (let [releasing-ids (set releasing-ids)
        default-value-id (:db/id (:logseq.property/default-value property))
        released (->> (distinct value-ids)
                      (keep #(d/entity db %))
                      (filter (fn [value]
                                (and (= (:db/id property)
                                        (:db/id (:logseq.property/created-from-property value)))
                                     (not (entity-util/page? value))
                                     (not (ldb/closed-value? value))
                                     (not= default-value-id (:db/id value))))))]
    (retract-value-blocks-tx db released (:db/ident property) releasing-ids)))

(defn- entity-ids
  [value]
  (cond
    (de/entity? value) [(:db/id value)]
    (coll? value) (keep #(when (de/entity? %) (:db/id %)) value)
    :else nil))

(defn batch-remove-property!
  ([conn block-ids property-id]
   (batch-remove-property! conn block-ids property-id {}))
  ([conn block-ids property-id opts]
   (throw-error-if-read-only-property property-id)
   (if (= :logseq.property/status property-id)
     (remove-status! conn block-ids opts {:outliner-op :batch-remove-property})
     (let [db @conn
           blocks (keep #(d/entity db (->eid %)) block-ids)]
       (validate-batch-deletion-of-property blocks property-id)
       (when (seq blocks)
         (when-let [property (d/entity db property-id)]
           (let [ids (map :db/id blocks)
                 values (mapcat #(entity-ids (get % property-id)) blocks)
                 ;; A missing value would display the default again.
                 cleared (when (:logseq.property/default-value property)
                           (for [block blocks :when (get block property-id)]
                             [:db/add (:db/id block) property-id :logseq.property/empty-placeholder]))
                 txs (concat (map #(vector :db/retract % property-id) ids)
                             cleared
                             (released-value-blocks-tx db property values ids))]
             (ldb/transact! conn txs {:outliner-op :batch-remove-property}))))))))

(defn- validate-batch-set-property
  [conn block-eids property-id v]
  (outliner-validate/disallow-editing-private-built-in-nodes (mapv #(d/entity @conn %) block-eids))
  (when (= property-id :block/tags)
    (let [replacing? (and (coll? v) (not (single-entity-ref? v)))]
      (when replacing?
        (validate-batch-deletion-of-property (map #(d/entity @conn %) block-eids) property-id))
      (doseq [tag-id (if replacing? v [v])]
        (outliner-validate/validate-tags-property @conn block-eids tag-id))))
  (when (= property-id :logseq.property.class/extends)
    (doseq [parent-id (->entity-ids @conn v)]
      (outliner-validate/validate-extends-property
       @conn
       (d/entity @conn parent-id)
       (map #(d/entity @conn %) block-eids)))))

(defn- normalize-default-url-property-value
  [conn property value]
  (if (number? value)
    (do
      (throw-error-if-invalid-property-value @conn property value)
      (:block/title (d/entity @conn value)))
    value))

(defn- normalize-and-validate-default-url-property-value
  [conn property value]
  (let [value' (normalize-default-url-property-value conn property value)]
    (when-not (qualified-keyword? value')
      (throw-error-if-invalid-new-property-value @conn property value'))
    ;; Keep the original id so replacement can retain a node's own value.
    (if (open-text-value @conn (:db/ident property) value) value value')))

(defn- normalize-and-validate-default-url-property-values
  [conn property value many?]
  (if (and many? (or (sequential? value) (set? value)))
    (distinct-text-values @conn (:db/ident property)
                          (mapv #(normalize-and-validate-default-url-property-value conn property %) value))
    (normalize-and-validate-default-url-property-value conn property value)))

(defn- throw-error-if-invalid-alias
  "Validate alias ownership invariants when adding a :block/alias value."
  [db source-block alias-id]
  (when (= alias-id (:db/id source-block))
    (throw (ex-info "Alias can't be the page itself"
                    {:type :notification
                     :payload {:type :error
                               :i18n-key :page.validation/alias-self
                               :message "Alias can't be the page itself."}})))
  (let [alias-entity (d/entity db alias-id)]
    (when-let [existing-owner (first (:block/_alias alias-entity))]
      (when (not= (:db/id existing-owner) (:db/id source-block))
        (throw (ex-info "Page is already an alias of another page"
                        {:type :notification
                         :payload {:type :error
                                   :i18n-key :page.validation/alias-duplicate-owner
                                   :message "This page is already an alias of another page."}}))))
    (when (seq (:block/alias alias-entity))
      (throw (ex-info "A page that has aliases can't be used as an alias"
                      {:type :notification
                       :payload {:type :error
                                 :i18n-key :page.validation/alias-owns-aliases
                                 :message "A page that has aliases can't be used as an alias."}}))))
  (when (seq (:block/_alias (d/entity db (:db/id source-block))))
    (throw (ex-info "A page that is an alias of another page can't have its own aliases"
                    {:type :notification
                     :payload {:type :error
                               :i18n-key :page.validation/alias-source-is-alias
                               :message "A page that is an alias of another page can't have its own aliases."}}))))

(defn- throw-error-if-batch-alias-targets
  [block-eids property-id]
  (when (and (= property-id :block/alias)
             (> (count block-eids) 1))
    (throw (ex-info "Aliases can't be batch-set on multiple pages"
                    {:type :notification
                     :payload {:type :error
                               :i18n-key :page.validation/alias-batch-multiple-owners
                               :message "Aliases can't be batch-set on multiple pages."}}))))

(defn- throw-error-no-matching-choice
  [value]
  (throw (ex-info "Invalid choice"
                  {:error :value-invalid
                   :value value
                   :type :notification
                   :payload {:message (str "\"" value "\" is not a choice for this property.")
                             :i18n-key :property.choice/not-allowed
                             :i18n-args [value]
                             :type :warning}})))

(defn- validate-choice-ids
  "Integer refs bypass label resolution, including stale ids from a picker."
  [db property value]
  (when (and (db-property-type/closed-value-property-types (:logseq.property/type property))
             (seq (:block/_closed-value-property property)))
    (let [choices (remove entity-util/recycled? (:block/_closed-value-property property))
          active-ids (set (map :db/id choices))]
      (doseq [id (if (coll? value) value [value])]
        (when-not (contains? active-ids id)
          (let [value-block (when (pos-int? id) (d/entity db id))]
            (when (and (not= :logseq.property/empty-placeholder (:db/ident value-block))
                       (or (seq active-ids) (and value-block (entity-util/recycled? value-block))))
              (throw-error-no-matching-choice id))))))))

(defn ^:large-vars/cleanup-todo batch-set-property!
  "Sets properties for multiple blocks. Automatically handles property value refs.
   For :many properties, passing a collection
   replaces existing values in one call, while passing a scalar preserves add-single-value behavior.
   For numbers, :entity-id? true forces a ref, false forces a literal for :number
   properties, and omission preserves automatic value/ref resolution."
  ([conn block-ids property-id v]
   (batch-set-property! conn block-ids property-id v {}))
  ([conn block-ids property-id v options]
   (assert property-id "property-id is nil")
   (throw-error-if-read-only-property property-id)
   (if (nil? v)
     (batch-remove-property! conn block-ids property-id options)
     (let [block-eids (map ->eid block-ids)
           _ (throw-error-if-batch-alias-targets block-eids property-id)
           _ (validate-batch-set-property conn block-eids property-id v)
           property (d/entity @conn property-id)
           _ (when (nil? property)
               (throw (ex-info (str "Property " property-id " doesn't exist yet") {:property-id property-id})))
           property-type (get property :logseq.property/type :default)
           many? (= :db.cardinality/many (:db/cardinality property))
           entity-id? (and (:entity-id? options) (number? v))
           ref? (contains? db-property-type/all-ref-property-types property-type)
           extends? (= property-id :logseq.property.class/extends)
           default-url-not-closed? (and (contains? #{:default :url} property-type)
                                        (not extends?)
                                        (not (seq (entity-plus/lookup-kv-then-entity property :property/closed-values))))
           v' (cond
                extends?
                (normalize-extends-value @conn v)

                (and ref? (not entity-id?))
                (if default-url-not-closed?
                  (normalize-and-validate-default-url-property-values conn property v many?)
                  (convert-ref-property-values conn property-id v property-type
                                               {:many? many? :entity-id? (:entity-id? options)}))

                :else
                v)
           _ (when (nil? v')
               (throw (ex-info "Property value must be not nil" {:v v})))
           _ (validate-choice-ids @conn property (if default-url-not-closed? v v'))
           blocks+values (doall
                          (keep
                           (fn [eid]
                             (if-let [block (d/entity @conn eid)]
                               (let [v' (if (and default-url-not-closed?
                                                 (not (and (keyword? v) entity-id?)))
                                          (convert-ref-property-values conn property-id v' property-type
                                                                       {:many? many?
                                                                        :block-id (:db/id block)})
                                          v')]
                                 (throw-error-if-self-value block v' ref?)
                                 (throw-error-if-invalid-property-value @conn property v')
                                 (when (= property-id :block/alias)
                                   (doseq [alias-id (if (coll? v') v' [v'])]
                                     (when (number? alias-id)
                                       (throw-error-if-invalid-alias @conn block alias-id))))
                                 [block v'])
                               (js/console.error "Skipping setting a block's property because the block id could not be found:" eid)))
                           block-eids))
           txs (mapcat (fn [[block v']] (build-normalized-property-value-tx-data conn block property-id v'))
                       blocks+values)
           ;; The blocks whose values build-property-value-tx-data replaces: a :many
           ;; property's values are replaced by a sequential value, and kept otherwise
           replacing (when ref?
                       (filter (fn [[_ v']] (replaces-property-values? many? v')) blocks+values))
           set-ids (set (mapcat (fn [[_ v']] (if (coll? v') v' [v'])) blocks+values))
           released-tx (released-value-blocks-tx @conn property
                                                 (remove set-ids
                                                         (mapcat (fn [[block _]] (entity-ids (get block property-id)))
                                                                 replacing))
                                                 (map (comp :db/id first) replacing))]
       (when (seq txs)
         (ldb/transact! conn (concat txs released-tx) {:outliner-op :batch-set-property}))))))

(defn remove-block-property!
  [conn eid property-id]
  (throw-error-if-read-only-property property-id)
  (let [eid (->eid eid)
        block (d/entity @conn eid)
        property (d/entity @conn property-id)
        tx-meta {:outliner-op :remove-block-property}]
    (when-not (contains? #{:logseq.property.class/extends :logseq.property/status} property-id)
      (validate-batch-deletion-of-property [block] property-id))
    (when block
      (cond
        (= :logseq.property/empty-placeholder (:db/ident (get block property-id)))
        nil

        (= :logseq.property/status property-id)
        (remove-status! conn [eid] {} tx-meta)

        (and (:logseq.property/default-value property)
             (= (:logseq.property/default-value property) (get block property-id)))
        (ldb/transact! conn
                       [{:db/id (:db/id block)
                         property-id :logseq.property/empty-placeholder}]
                       tx-meta)

        (and (ldb/class? block) (= property-id :logseq.property.class/extends))
        (ldb/transact! conn
                       [[:db/retract (:db/id block) :logseq.property.class/extends]
                        [:db/add (:db/id block) :logseq.property.class/extends :logseq.class/Root]]
                       tx-meta)

        (contains? db-property/db-attribute-properties property-id)
        (ldb/transact! conn
                       [[:db/retract (:db/id block) property-id]]
                       tx-meta)

        :else
        (batch-remove-property! conn [eid] property-id)))))

(defn- set-block-db-attribute!
  [conn block property property-id raw-v tx-v]
  (let [validation-db @conn
        validation-v (if (and (= :db.type/ref (:db/valueType property))
                              (some? tx-v))
                       tx-v
                       raw-v)]
    (throw-error-if-invalid-property-value validation-db property validation-v)
    (when (= property-id :block/alias)
      (doseq [alias-id (if (coll? tx-v) tx-v [tx-v])]
        (throw-error-if-invalid-alias validation-db block alias-id)))
    (let [tx-data (cond->
                   [{:db/id (:db/id block) property-id tx-v}]
                    (= property-id :logseq.property.class/extends)
                    (conj [:db/retract (:db/id block) :logseq.property.class/extends :logseq.class/Root]))]
      (ldb/transact! conn tx-data
                     {:outliner-op :save-block}))))

(defn- delete-replaced-value-blocks!
  "Deletes the value blocks of `property` (with their children) in `value-ids`
  that no node holds any more, e.g. the old text of a property that was just set
  to another text. A value block that another node still holds is kept."
  [conn property value-ids]
  (let [db @conn
        orphans (->> value-ids
                     (keep #(d/entity db %))
                     (filter (fn [value]
                               (and (= (:db/id property)
                                       (:db/id (:logseq.property/created-from-property value)))
                                    (not (entity-util/page? value))
                                    (not (ldb/closed-value? value))
                                    (not= (:db/id (:logseq.property/default-value property))
                                          (:db/id value))
                                    (empty? (d/q '[:find [?e ...]
                                                   :in $ ?property-ident ?value-id
                                                   :where [?e ?property-ident ?value-id]]
                                                 db (:db/ident property) (:db/id value)))))))
        tx-data (->> orphans
                     (mapcat (fn [value]
                               (cons (:db/id value)
                                     (ldb/get-block-full-children-ids db (:db/id value)))))
                     distinct
                     (map (fn [block-id] [:db/retractEntity block-id])))]
    (when (seq tx-data)
      (ldb/transact! conn tx-data {:outliner-op :save-block}))))

(defn ^:large-vars/cleanup-todo set-block-property!
  "Updates a block property's value for an existing property-id and block.  If
  property is a ref type, automatically handles a raw property value i.e. you
  can pass \"value\" instead of the property value entity. Also handle db
  attributes as properties"
  [conn block-eid property-id v]
  (ldb/batch-transact-with-temp-conn!
   conn
   {:outliner-op :set-block-property}
   (fn [conn]
     (throw-error-if-read-only-property property-id)
     (let [block-eid (->eid block-eid)
           _ (assert (qualified-keyword? property-id) "property-id should be a keyword")
           block (d/entity @conn block-eid)
           db-attribute? (some? (db-schema/schema property-id))
           property (d/entity @conn property-id)
           _ (when-not (and block property)
               (throw (ex-info "Set block property failed: block or property doesn't exist"
                               {:block-eid block-eid
                                :property-id property-id
                                :block block
                                :property property})))
           property-type (get property :logseq.property/type :default)
           ref? (db-property-type/all-ref-property-types property-type)
           extends? (= property-id :logseq.property.class/extends)
           v' (cond
                extends?
                (normalize-extends-value @conn v)

                ref?
                (let [v' (convert-ref-property-value conn property-id v property-type {:block-id block-eid})]
                  ;; nil removes the property, so a value that matches no choice must not become nil
                  (when (and (some? v) (nil? v')
                             (seq (entity-plus/lookup-kv-then-entity property :property/closed-values)))
                    (throw-error-no-matching-choice v))
                  (when (some? v')
                    (validate-choice-ids @conn property v'))
                  v')

                :else
                v)]
       (if (nil? v')
         (remove-block-property! conn block-eid property-id)
         (do
           (when (= property-id :block/tags)
             (outliner-validate/validate-tags-property @conn [block-eid] v'))
           (when extends?
             (doseq [parent-id (->entity-ids @conn v')]
               (outliner-validate/validate-extends-property @conn (d/entity @conn parent-id) [block])))
           (cond
             db-attribute?
             (set-block-db-attribute! conn block property property-id v v')

             :else
             (let [existing-value (get block property-id)
                   many? (= :db.cardinality/many (:db/cardinality property))
                   many-ref-value-ids (fn [value]
                                        (->> (cond
                                               (nil? value) []
                                               (de/entity? value) [value]
                                               (coll? value) value
                                               :else [value])
                                             (map (fn [item]
                                                    (if (de/entity? item)
                                                      (:db/id item)
                                                      item)))
                                             set))
                   value-matches? (if ref?
                                    (if (and many? (coll? v'))
                                      (= (many-ref-value-ids existing-value)
                                         (many-ref-value-ids v'))
                                      (= existing-value v'))
                                    (= existing-value v'))]
               (throw-error-if-self-value block v' ref?)
               (when-not value-matches?
                 (raw-set-block-property! conn block property v')
                 (when ref?
                   (let [old-ids (many-ref-value-ids existing-value)
                         new-ids (many-ref-value-ids v')]
                     (delete-replaced-value-blocks!
                      conn property
                      (if (and many? (not (coll? v')))
                        #{}
                        (set/difference old-ids new-ids))))))))))))))

(defn upsert-property!
  "Updates property if property-id is given. Otherwise creates a property
    with the given property-id or :property-name option. When a property is created
    it is ensured to have a unique :db/ident"
  [conn property-id schema {:keys [property-name properties] :as opts}]
  (let [db @conn
        db-ident (or property-id
                     (try (db-property/create-user-property-ident-from-name property-name)
                          (catch :default e
                            (throw (ex-info (str e)
                                            {:type :notification
                                             :payload {:message "Property failed to create. Please try a different property name."
                                                       :i18n-key :property/create-error
                                                       :type :error}})))))]
    (assert (qualified-keyword? db-ident))
    (when (and (contains? #{:checkbox} (:logseq.property/type schema))
               (= :db.cardinality/many (:db/cardinality schema)))
      (throw (ex-info ":checkbox property doesn't allow multiple values"
                      {:property-id property-id
                       :schema schema})))
    (if-let [property (and (qualified-keyword? property-id) (d/entity db db-ident))]
      (update-property conn db-ident property schema opts)
      (let [k-name (or (and property-name (name property-name))
                       (name property-id))
            db-ident' (db-ident/ensure-unique-db-ident @conn db-ident)]
        (assert (some? k-name)
                (prn "property-id: " property-id ", property-name: " property-name))
        ;; e2ee titles are ciphertext packages, not validatable page titles
        (when-not (:e2ee? opts)
          (outliner-validate/validate-page-title k-name {:node {:db/ident db-ident'}})
          (outliner-validate/validate-page-title-characters k-name {:node {:db/ident db-ident'}})
          (outliner-validate/validate-property-title k-name {:node {:db/ident db-ident'}}))
        (let [db-id (:db/id properties)
              page (when (integer? db-id)
                     (d/entity db db-id))
              _ (outliner-validate/validate-page-to-property-conversion page)
              opts' (cond-> {:title k-name
                             :properties properties}
                      (integer? db-id)
                      (assoc :block-uuid (:block/uuid page)))
              tx-data (concat
                       [(cond-> (sqlite-util/build-new-property db-ident' schema opts')
                          (:e2ee? opts) (assoc :block/name (:encrypted-name opts)))]
                       ;; Convert page to property
                       (when db-id
                         [[:db/retract db-id :block/tags :logseq.class/Page]]))]
          (ldb/transact! conn tx-data
                         {:outliner-op :upsert-property}))
        (d/entity @conn db-ident')))))

(defn- node-value-target-id
  "Resolves a :node property value to the id of the node it targets. Such
   values can be hidden property value blocks whose :block/title is the
   target's uuid. Only resolves value blocks created by property-ident
   itself — a value block created for another property carries its own
   content even when stored under this property."
  [db value property-ident]
  (let [entity (if (de/entity? value) value (d/entity db value))]
    (if-let [target-uuid (and entity
                              (= property-ident
                                 (:db/ident (:logseq.property/created-from-property entity)))
                              (some-> (:block/title entity) parse-uuid))]
      (or (:db/id (d/entity db [:block/uuid target-uuid]))
          (:db/id entity))
      (:db/id entity))))

(defn batch-delete-property-value!
  "batch delete value when a property has multiple values"
  [conn block-eids property-id property-value]
  (let [block-eids (map ->eid block-eids)
        ;; The source may itself be removed earlier in this batch.
        picked (open-text-value @conn property-id property-value)]
    (ldb/batch-transact-with-temp-conn!
     conn
     {:outliner-op :batch-delete-property-value}
     (fn [conn]
       (when-let [property (d/entity @conn property-id)]
         (when (and (db-property/many? property)
                    (not (some #(= property-id (:db/ident (d/entity @conn %))) block-eids)))
           (when (= property-id :block/tags)
             (outliner-validate/validate-tags-property-deletion @conn block-eids property-value))
           (if (= property-id :block/tags)
             (let [tx-data (map (fn [id] [:db/retract id property-id property-value]) block-eids)]
               (ldb/transact! conn tx-data {:outliner-op :save-block}))
             (doseq [block-eid block-eids]
               (when-let [block (d/entity @conn block-eid)]
                 (let [current-val (get block property-id)
                       node? (= :node (:logseq.property/type property))
                       direct-id (some (fn [v]
                                        (let [v-id (if (de/entity? v) (:db/id v) v)]
                                          (when (or (= property-value v)
                                                    (= property-value v-id)
                                                    (and node?
                                                         (= property-value
                                                            (node-value-target-id @conn v property-id))))
                                            v-id)))
                                      (if (coll? current-val) current-val [current-val]))
                       match-id (or direct-id (matching-text-id block property-id picked))]
                   (if (and match-id (= 1 (count current-val)))
                     (remove-block-property! conn (:db/id block) property-id)
                     (when match-id
                       (ldb/transact! conn
                                      (concat
                                       [[:db/retract (:db/id block) property-id match-id]]
                                       (released-value-blocks-tx @conn property [match-id] [(:db/id block)]))
                                      {:outliner-op :save-block})))))))))))))

(defn delete-property-value!
  "Delete value if a property has multiple values"
  [conn block-eid property-id property-value]
  (batch-delete-property-value! conn [block-eid] property-id property-value))

(defn ^:api get-classes-parents
  [tags]
  (ldb/get-classes-parents tags))

(defn ^:api get-class-properties
  [class]
  (let [class-parents (get-classes-parents [class])]
    (->> (mapcat (fn [class]
                   (:logseq.property.class/properties class)) (concat [class] class-parents))
         (common-util/distinct-by :db/id)
         (ldb/sort-by-order))))

(defn ^:api get-block-classes
  [db eid]
  (let [block (d/entity db eid)
        classes (->> (:block/tags block)
                     (sort-by :block/name)
                     (filter ldb/class?))
        class-parents (get-classes-parents classes)]
    (->> (concat classes class-parents)
         (filter (fn [class]
                   (seq (:logseq.property.class/properties class)))))))

(defn ^:api get-block-classes-properties
  [db eid]
  (let [block (d/entity db eid)
        classes (->> (:block/tags block)
                     (sort-by :block/name))
        class-parents (get-classes-parents classes)
        all-classes (->> (concat classes class-parents)
                         (filter (fn [class]
                                   (seq (:logseq.property.class/properties class)))))
        all-properties (-> (mapcat (fn [class]
                                     (:logseq.property.class/properties class)) all-classes)
                           distinct)]
    {:classes classes
     :all-classes all-classes           ; block own classes + parent classes
     :classes-properties all-properties}))

(defn ^:api get-block-full-properties
  "Get block's full properties including its own and classes' properties"
  [db eid]
  (let [block (d/entity db eid)]
    (->>
     (concat
      (map (fn [ident] (d/entity db ident)) (keys (entity-plus/lookup-kv-then-entity block :block/properties)))
      (:classes-properties (get-block-classes-properties db eid)))
     (common-util/distinct-by :db/id))))

(defn- schema-or-tag-related-property?
  [property-id]
  (let [property-ns (some-> property-id namespace)]
    (or (= :block/tags property-id)
        (= "logseq.property.class" property-ns)
        (contains? db-property/schema-properties property-id))))

(defn- tag-class-page?
  [db block]
  (or (= :logseq.class/Tag (:db/ident block))
      (and db
           (ldb/class-instance? (entity-plus/entity-memoized db :logseq.class/Tag) block))))

(defn- bottom-position-property?
  [_db _block property]
  (let [property-id (:db/ident property)
        property-type (:logseq.property/type property)
        node-many? (and (= :node property-type)
                        (= :db.cardinality/many (:db/cardinality property)))
        default-bottom? (and (not (contains? #{:url :asset} property-type))
                             (or node-many?
                                 (not= :default property-type)
                                 (seq (:property/closed-values property)))
                             (not (schema-or-tag-related-property? property-id)))]
    default-bottom?))

(defn- resolved-property-position
  [db block property]
  (let [ui-position (:logseq.property/ui-position property)]
    (cond
      (contains? #{:properties :block-left :block-right :block-below} ui-position)
      ui-position

      (bottom-position-property? db block property)
      :block-below

      :else
      :properties)))

(defn- property-with-position?
  [db property-id block position {:keys [allow-empty-block-below?]}]
  (when-let [property (entity-plus/entity-memoized db property-id)]
    (let [property-position' (resolved-property-position db block property)]
      (and
       (not (false? (:logseq.property/public? property)))
       (= property-position' position)
       (not (and (:logseq.property/hide-empty-value property)
                 (nil? (get block property-id))))
       (not (:logseq.property/hide? property))
       (not (and
             (= property-position' :block-below)
             (nil? (get block property-id))
             (not allow-empty-block-below?)
             (not (tag-class-page? db block))))))))

(defn property-with-other-position?
  [db block property]
  (not= :properties (resolved-property-position db block property)))

(defn get-block-positioned-properties
  [db eid position]
  (let [block (d/entity db eid)
        own-properties (:block.temp/property-keys block)
        classes-properties (when-not (tag-class-page? db block)
                             (:classes-properties (get-block-classes-properties db eid)))
        classes-properties-set (set (map :db/ident classes-properties))
        positioned-property-ids (if (tag-class-page? db block)
                                  (distinct own-properties)
                                  (->> classes-properties
                                       (map :db/ident)
                                       (concat own-properties)
                                       distinct))]
    (->> positioned-property-ids
         (filter (fn [id]
                   (property-with-position? db id block position
                                            {:allow-empty-block-below?
                                             (contains? classes-properties-set id)})))
         (map #(d/entity db %))
         (ldb/sort-by-order))))

(defn- build-closed-value-tx
  [db property resolved-value {:keys [id icon scoped-class-id]}]
  (let [block (when id (d/entity db [:block/uuid id]))
        block-id (or id (ldb/new-block-id))
        icon (when-not (and (string? icon) (string/blank? icon)) icon)
        tx-data (if block
                  [(cond->
                    (outliner-core/block-with-updated-at
                     (merge
                      {:block/uuid id
                       :block/closed-value-property (:db/id property)}
                      (if (db-property-type/property-value-content? (:logseq.property/type block) property)
                        {:logseq.property/value resolved-value}
                        {:block/title resolved-value})))
                     icon
                     (assoc :logseq.property/icon icon))]
                  (let [max-order (:block/order (last (entity-plus/lookup-kv-then-entity property :property/closed-values)))
                        new-block (-> (db-property-build/build-closed-value-block block-id nil resolved-value
                                                                                  property {:icon icon})
                                      (assoc :block/order (db-order/gen-key max-order nil)))]
                    [new-block
                     (outliner-core/block-with-updated-at
                      {:db/id (:db/id property)})]))
        tx-data' (if (and (:db/id block) (nil? icon))
                   (conj tx-data [:db/retract (:db/id block) :logseq.property/icon])
                   tx-data)]
    (cond-> (vec tx-data')
      scoped-class-id
      (conj [:db/add [:block/uuid block-id] :logseq.property/choice-classes scoped-class-id]))))

(declare promote-values-to-choices!)

(defn- held-open-values
  "Only values still held by a node need conversion. History alone is not a holder."
  [db property]
  (->> (d/datoms db :avet :logseq.property/created-from-property (:db/id property))
       (map #(d/entity db (:e %)))
       (remove ldb/closed-value?)
       (remove entity-util/page?)
       (filter #(seq (d/datoms db :avet (:db/ident property) (:db/id %))))))

(defn- non-choice-values-to-choices!
  [conn property-id]
  (let [property (d/entity @conn property-id)
        held (held-open-values @conn property)]
    (when (seq held)
      (promote-values-to-choices! conn property held held))))

(defn ^:large-vars/cleanup-todo upsert-closed-value!
  "id should be a block UUID or nil. The property's other values become choices too."
  [conn property-id {:keys [id value description _scoped-class-id] :as opts}]
  (assert (or (nil? id) (uuid? id)))
  (let [db @conn
        property (d/entity db property-id)
        property-type (:logseq.property/type property)]
    (when (contains? db-property-type/closed-value-property-types property-type)
      (let [value' (if (string? value) (string/trim value) value)
            resolved-value (convert-property-input-string nil property value')
            validate-message (validate-property-value-aux
                              (get-property-value-schema @conn property-type property {:new-closed-value? true})
                              resolved-value
                              {:many? (db-property/many? property)})]
        (cond
          (some (fn [b]
                  (and (= (str resolved-value) (str (or (db-property/closed-value-content b)
                                                        (:block/uuid b))))
                       (not= id (:block/uuid b))))
                (entity-plus/lookup-kv-then-entity property :property/closed-values))
          (throw (ex-info "Closed value choice already exists"
                          {:error :value-exists
                           :type :notification
                           :payload {:message "Choice already exists."
                                     :i18n-key :property.choice/already-exists
                                     :type :warning}}))

          validate-message
          (throw (ex-info "Invalid property value"
                          {:error :value-invalid
                           :type :notification
                           :payload {:message (str "Invalid choice \"" value' "\" for this property: " validate-message ".")
                                     :i18n-key :property.choice/invalid
                                     :i18n-args [value' validate-message]
                                     :type :warning}}))

          (nil? resolved-value)
          nil

          :else
          (let [tx-data (build-closed-value-tx @conn property resolved-value opts)]
            (ldb/batch-transact-with-temp-conn!
             conn
             {:outliner-op :upsert-closed-value}
             (fn [conn]
               (ldb/transact! conn tx-data)
               (non-choice-values-to-choices! conn property-id)
               (when (seq description)
                 (if-let [desc-ent (and id (:logseq.property/description (d/entity db [:block/uuid id])))]
                   (ldb/transact! conn
                                  [(outliner-core/block-with-updated-at {:db/id (:db/id desc-ent)
                                                                         :block/title description})])
                   (set-block-property! conn
                                        [:block/uuid (or id (:block/uuid (first tx-data)))]
                                        :logseq.property/description
                                        description)))))))))))

(defn- same-text-values-to-choices-tx
  "The value blocks of `property` whose content is the content of one of
  `choices` (:copies), and the tx data making the nodes and history records
  that hold them hold that choice instead (:repoint-tx), so the copies can be
  deleted. Otherwise they stay values that aren't choices, which validate-db
  deletes."
  [db property held choices]
  (let [property-ident (:db/ident property)
        choice-ids (set (map :db/id choices))
        choice-by-content (into {} (map (juxt db-property/property-value-content identity)) choices)
        default-value-id (:db/id (:logseq.property/default-value property))
        copies (->> held
                    (remove #(contains? choice-ids (:db/id %)))
                    (keep (fn [value]
                            (when-let [choice (choice-by-content (db-property/property-value-content value))]
                              [value choice]))))]
    ;; Promoting a recycled value exposes it. Skipping it leaves an invalid
    ;; non-choice reference that graph validation would retract.
    (when (some entity-util/recycled? held)
      (throw (ex-info "Property values in the recycle bin"
                      {:type :notification
                       :payload {:message "Restore or permanently delete blocks with this property in the recycle bin before adding choices."
                                 :i18n-key :property.choice/recycled-values
                                 :type :warning}})))
    (when (some #(not (contains? choice-by-content (db-property/property-value-content %))) held)
      (throw (ex-info "Incomplete choice list"
                      {:type :notification
                       :payload {:message "Include all current property values when converting them to choices."
                                 :i18n-key :property.choice/incomplete-values
                                 :type :warning}})))
    {:copies (remove #(= default-value-id (:db/id %)) (map first copies))
     ;; The property history that records a copy records the choice instead: deleting
     ;; the copy would delete those history records
     :repoint-tx (mapcat (fn [[value choice]]
                           (concat
                            (mapcat (fn [{holder-id :e}]
                                      [[:db/retract holder-id property-ident (:db/id value)]
                                       [:db/add holder-id property-ident (:db/id choice)]])
                                    (d/datoms db :avet property-ident (:db/id value)))
                            (map (fn [history]
                                   [:db/add (:db/id history) :logseq.property.history/ref-value (:db/id choice)])
                                 (:logseq.property.history/_ref-value value))))
                         copies)}))

(defn- promote-values-to-choices!
  [conn property held candidates]
  (let [choices (db-property/get-closed-property-values @conn (:db/ident property))
        choice-contents (set (map db-property/property-value-content choices))
        values (->> candidates
                    (remove entity-util/recycled?)
                    (remove #(contains? choice-contents (db-property/property-value-content %)))
                    (common-util/distinct-by db-property/property-value-content))
        {:keys [copies repoint-tx]} (same-text-values-to-choices-tx @conn property held (concat choices values))]
    (when (some #(seq (d/datoms @conn :avet :block/parent (:db/id %))) (concat values copies))
      (throw (ex-info "Property values have children"
                      {:type :notification
                       :payload {:message "Move child blocks out of property values before converting them to choices."
                                 :i18n-key :property.choice/has-children
                                 :type :warning}})))
    (when (or (seq values) (seq repoint-tx))
      (let [property-db-id (:db/id property)
            value-property-tx (map (fn [id]
                                     {:db/id id
                                      :block/closed-value-property property-db-id
                                      :block/parent property-db-id
                                      :block/page property-db-id})
                                   (map :db/id values))
            property-tx (outliner-core/block-with-updated-at {:db/id property-db-id})]
        (ldb/transact! conn (concat [property-tx] value-property-tx repoint-tx)
                       {:outliner-op :add-existing-values-to-closed-values})
        (when (seq copies)
          (ldb/transact! conn
                         (retract-value-blocks-tx @conn copies nil #{})
                         {:outliner-op :add-existing-values-to-closed-values}))))))

(defn add-existing-values-to-closed-values!
  "Adds existing values as choices. All held values must be covered.
  A value whose content is already a choice's, or another given value's, isn't
  added: the nodes that hold it hold that choice instead."
  [conn property-id values]
  (when-let [property (d/entity @conn property-id)]
    (when (seq values)
      (let [values' (remove string/blank? values)]
        (assert (every? uuid? values') "existing values should all be UUIDs")
        (promote-values-to-choices! conn property (held-open-values @conn property)
                                    (keep #(d/entity @conn [:block/uuid %]) values'))))))

(defn delete-closed-value!
  "Returns true when deleted or if not deleted displays warning and returns false"
  [conn property-id value-block-id]
  (when (or (nil? property-id)
            (nil? value-block-id))
    (throw (ex-info "empty property-id or value-block-id when delete-closed-value!"
                    {:property-id property-id
                     :value-block-id value-block-id})))
  (let [property (d/entity @conn property-id)]
    (when-not (ldb/property? property)
      (throw (ex-info "Invalid property" {:property-id property-id})))
    (when-let [value-block (d/entity @conn value-block-id)]
      (if (ldb/built-in? value-block)
        (throw (ex-info "The choice can't be deleted"
                        {:type :notification
                         :payload {:message "The choice can't be deleted because it's built-in."
                                   :i18n-key :property.choice/cant-delete-built-in
                                   :type :warning}}))
        (let [tx-data (conj (:tx-data (outliner-core/delete-blocks @conn [value-block] {}))
                            (outliner-core/block-with-updated-at {:db/id (:db/id property)}))]
          (ldb/transact! conn tx-data
                         {:outliner-op :delete-closed-value}))))))

(defn class-add-property!
  [conn class-id property-id]
  (when-not (contains? #{:logseq.property/empty-placeholder} property-id)
    (when-let [class (d/entity @conn class-id)]
      (if (ldb/class? class)
        (when-let [property (d/entity @conn property-id)]
          (when (ldb/property? property)
            (ldb/transact! conn
                           [[:db/add (:db/id class) :logseq.property.class/properties property-id]]
                           {:outliner-op :class-add-property})))
        (throw (ex-info "Can't add a property to a block that isn't a class"
                        {:class-id class-id :property-id property-id}))))))

(defn class-remove-property!
  [conn class-id property-id]
  (when-let [class (d/entity @conn class-id)]
    (when (ldb/class? class)
      (when-let [property (d/entity @conn property-id)]
        (when (ldb/property? property)
          (when-not (ldb/built-in-class-property? class property)
            (ldb/transact! conn
                           [[:db/retract (:db/id class) :logseq.property.class/properties property-id]]
                           {:outliner-op :class-remove-property})))))))
