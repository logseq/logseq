(ns logseq.api.block
  "Block related apis"
  (:require [cljs-bean.core :as bean]
            [clojure.string :as string]
            [frontend.db.async :as db-async]
            [frontend.handler.db-based.property.util :as db-pu]
            [frontend.modules.outliner.op :as outliner-op]
            [frontend.modules.outliner.tree :as outliner-tree]
            [frontend.modules.outliner.ui :as ui-outliner-tx]
            [frontend.state :as state]
            [frontend.util :as util]
            [goog.object :as gobj]
            [logseq.db.frontend.db-ident :as db-ident]
            [logseq.db.frontend.property :as db-property]
            [logseq.db.frontend.property.type :as db-property-type]
            [logseq.sdk.utils :as sdk-utils]
            [promesa.core :as p]))

(def plugin-property-prefix "plugin.property.")
(def plugin-class-prefix "plugin.class.")
(def user-property-prefix db-property/default-user-namespace)
(def user-class-prefix "user.class")

(defn sanitize-user-property-name
  [k]
  (if (string? k)
    (-> k (string/trim)
        (string/replace " " "")
        (string/replace #"^[:_\s]+" ""))
    (str k)))

(defn- plugin-local-instance?
  "True when `plugin` is an LSPlugin.PluginLocal instance (third-party plugin)."
  [^js plugin]
  (boolean
   (when (and plugin (exists? js/window))
     (when-let [PluginLocal (some-> (gobj/get js/window "LSPlugin")
                                    (gobj/get "PluginLocal"))]
       (try
         (instance? PluginLocal plugin)
         (catch :default _
           false))))))

(defn- caller-plugin-id
  []
  (when (exists? js/window)
    (gobj/get js/window "$$callerPluginID")))

(defn- unbound-plugin-this?
  "True when `plugin` is not a real JS receiver.

  Production plugin calls bind `this` to PluginLocal. HTTP /api binds `this` to
  window.logseq.api. ClojureScript unit tests call these functions with no
  receiver, so `this` is nil or the global object."
  [plugin]
  (or (nil? plugin)
      (undefined? plugin)
      (identical? plugin js/globalThis)
      (and (exists? js/window) (identical? plugin js/window))))

(defn get-sanitized-plugin-id
  "Plugin id for a PluginLocal caller, otherwise nil for authenticated HTTP API / user calls.

  HTTP /api must not read window.$$callerPluginID: that global stays set for the
  duration of an awaited plugin call. Only the unbound-`this` unit-test path
  may use the $$callerPluginID helper."
  [^js plugin]
  (cond
    (plugin-local-instance? plugin)
    (or (some->> (.-id plugin) sanitize-user-property-name)
        (throw (ex-info "Can't get current plugin id"
                        {:plugin plugin})))

    (unbound-plugin-this? plugin)
    (some-> (caller-plugin-id) sanitize-user-property-name)

    :else
    nil))

(defn plugin-caller?
  "True when the current API call is from a third-party PluginLocal plugin."
  [plugin]
  (some? (get-sanitized-plugin-id plugin)))

(defn resolve-property-prefix-for-db
  [^js plugin]
  (if-let [plugin-id (get-sanitized-plugin-id plugin)]
    (str plugin-property-prefix plugin-id)
    user-property-prefix))

(defn- property-name->title
  [property-name]
  (-> (if-not (string? property-name)
        (str property-name)
        property-name)
      string/trim
      (string/replace #"^:+" "")
      string/trim))

(defn get-db-ident-from-property-name
  "Resolves a property :db/ident.

  Unqualified names stay in the caller's namespace (`plugin.property.<id>` for
  PluginLocal plugins, `user.property` for authenticated HTTP API callers).
  Qualified idents (`user.property/…`, `logseq.property/…`,
  `plugin.property.<id>/…`) are used as-is so a caller can set values on an
  existing property without taking over short names."
  [property-name plugin]
  (let [property-name' (property-name->title property-name)
        property-key (keyword property-name')]
    (if (qualified-keyword? property-key)
      property-key
      (let [property-ns (resolve-property-prefix-for-db plugin)]
        (keyword property-ns (db-ident/normalize-ident-name-part property-name'))))))

(defn resolve-class-prefix-for-db
  [^js plugin]
  (if-let [plugin-id (get-sanitized-plugin-id plugin)]
    (str plugin-class-prefix plugin-id)
    user-class-prefix))

(defn plugin-property-key?
  [ident]
  (and (qualified-keyword? ident)
       (string/starts-with? (namespace ident) plugin-property-prefix)))

(defn user-property-key?
  [ident]
  (and (qualified-keyword? ident)
       (= user-property-prefix (namespace ident))))

(defn caller-can-remove-property?
  "Plugins may only remove their own `plugin.property.<id>/*` properties.
   Authenticated HTTP API callers may remove unused `user.property/*` properties."
  [plugin property-ident]
  (let [ident-ns (namespace property-ident)]
    (if-let [plugin-id (get-sanitized-plugin-id plugin)]
      (= (str plugin-property-prefix plugin-id) ident-ns)
      (user-property-key? property-ident))))

(defn into-readable-db-properties
  [properties]
  (some-> properties
          (db-pu/readable-properties
           {:original-key? true :key-fn str})))

(defn parse-property-json-value-if-need
  [ident property-value]
  (if (and (string? property-value)
           (or (plugin-property-key? ident)
               (user-property-key? ident)))
    (p/let [prop (db-async/<get-block (state/get-current-repo) ident {:children? false})]
      (if (= (:logseq.property/type prop) :json)
        (try
          (js/JSON.parse property-value)
          (catch js/Error _e
            property-value))
        property-value))
    property-value))

(defn ensure-property-upsert-control
  "Callers may only upsert properties in their own namespace."
  [plugin property-ident property-name]
  (when-not (= (resolve-property-prefix-for-db plugin)
               (namespace property-ident))
    (throw (ex-info (if (plugin-caller? plugin)
                      "Plugins can only upsert its own properties"
                      "HTTP API can only upsert user properties")
                    {:property property-name
                     :property-ident property-ident}))))

(defn- convert-json-and-string
  [property-type value]
  (cond
    (and (= :json property-type) (not (string? value)))
    (js/JSON.stringify (bean/->js value))

    (and (= :string property-type) (not (string? value)))
    (str value)

    :else
    value))

(defn- infer-property-type
  [value]
  (cond
    (boolean? value) :checkbox
    (or (number? value)
        (and (sequential? value) (every? number? value))) :number
    (or (db-property-type/url? value)
        (and (sequential? value) (every? db-property-type/url? value))) :url
    (map? value) :json
    :else :default))

(defn- set-block-properties!
  [plugin block-id properties {:keys [page-id reset-property-values entity-id?]}]
  (ui-outliner-tx/transact!
   {:outliner-op :set-block-properties
    :ui/page-id page-id}
   (doseq [[property-id property-ident value schema property] properties]
     (when-not (qualified-keyword? property-ident)
       (js/console.error (str "Invalid property id: " property-id))
       (throw (ex-info "Invalid property id" {:property-id property-id
                                              :property-ident property-ident})))
     (let [property-type (or (:logseq.property/type property)
                             (some-> (:type schema) keyword)
                             (and (nil? property)
                                  (infer-property-type value)))
           cardinality (or (:db/cardinality property)
                           (if (and (or (= "many" (:cardinality schema))
                                        (sequential? value))
                                    (not= (:cardinality schema) "one"))
                             :db.cardinality/many
                             :db.cardinality/one))
           _ (when (and (= cardinality :many) (= property-type :json))
               (throw (ex-info ":json type doesn't support multiple values" {:property-id property-ident})))
           error-data {:property-id property-id
                       :property-ident property-ident
                       :schema schema
                       :value value}
           schema' {:logseq.property/type property-type
                    :db/cardinality cardinality}
           many? (= cardinality :db.cardinality/many)
           value' (if (and many? (not (sequential? value)))
                    (when value [value])
                    value)]

       (when (and property schema)
         (throw (ex-info "Use `upsert_property` to modify existing property's schema"
                         error-data)))

       (when-not property-type
         (throw (ex-info (str "Missing `type` in schema for property: " property-id)
                         error-data)))

       (when (and (not many?) (sequential? value))
         (throw (ex-info (util/format "Property %s has cardinality `one` but passed multiple values" property-id)
                         error-data)))

       (when-not property
         (ensure-property-upsert-control plugin property-ident property-id)
         (outliner-op/upsert-property! property-ident schema' {:property-name property-id}))

       (cond
         (or (nil? value') (and many? reset-property-values (empty? value')))
         (outliner-op/remove-block-property! block-id property-ident)

         (and many? reset-property-values)
         (outliner-op/batch-set-property! [block-id] property-ident
                                          (mapv #(convert-json-and-string property-type %) value')
                                          {:entity-id? (true? entity-id?)})

         :else
         (doseq [item (if many? value' [value'])]
           (if (and (= :number property-type) (some? item))
             (outliner-op/batch-set-property! [block-id] property-ident item
                                              {:entity-id? (true? entity-id?)})
             (outliner-op/set-block-property! block-id property-ident
                                              (convert-json-and-string property-type item)))))))))

(defn db-based-save-block-properties!
  [block properties & {:keys [page-id plugin schema reset-property-values entity-id?]}]
  (when-let [block-id (and (seq properties) (:block/uuid block))]
    (let [properties (mapv (fn [[k v]]
                             (let [ident (get-db-ident-from-property-name k plugin)]
                               [k ident v (get schema k)]))
                           properties)
          property-idents (mapv second properties)]
      (p/let [property-results (db-async/<get-blocks (state/get-current-repo)
                                                     property-idents
                                                     {:children? false})
              properties (mapv (fn [[property-id ident value property-schema] result]
                                 [property-id ident value property-schema (:block result)])
                               properties
                               (or property-results []))]
        (set-block-properties! plugin block-id properties {:page-id page-id
                                                           :reset-property-values reset-property-values
                                                           :entity-id? entity-id?})))))

(defn <sync-children-blocks!
  [block]
  (when block
    (p/let [parent (db-async/<get-block-parent (state/get-current-repo) (:block/uuid block))]
      (when-let [parent-uuid (:block/uuid parent)]
        (db-async/<get-block (state/get-current-repo) parent-uuid {:children? true})))))

(defn- immediate-children
  [block children]
  (filter #(= (:db/id block) (get-in % [:block/parent :db/id])) children))

(defn- compact-normalized-refs
  [block]
  (cond-> block
    (contains? block "refs")
    (update "refs" #(mapv (fn [ref] (select-keys ref ["id"])) %))

    (:refs block)
    (update :refs #(mapv (fn [ref] (select-keys ref [:id])) %))))

(defn get_block
  [id-or-uuid ^js opts]
  (when id-or-uuid
    (p/let [{:keys [includeChildren]} (bean/->clj opts)
            repo (state/get-current-repo)
            id (cond
                 (number? id-or-uuid) id-or-uuid
                 (uuid? id-or-uuid) id-or-uuid
                 :else (sdk-utils/uuid-or-throw-error id-or-uuid))
            {:keys [block children]}
            (if includeChildren
              (db-async/<get-block-with-children repo id {:children? true
                                                          :include-collapsed-children? true})
              (p/let [block (db-async/<get-block repo id {:children? false})
                      children (when block
                                 (db-async/<get-block-immediate-children repo (:block/uuid block)))]
                {:block block
                 :children children}))]
      (when (and block
                 (or (true? (some-> opts (.-includePage)))
                     (not (contains? block :block/name))))
        (let [block (if includeChildren
                      (-> (outliner-tree/blocks->vec-tree (cons block children) (:block/uuid block))
                          first)
                      (assoc block :block/children
                             (map #(list :uuid (:block/uuid %))
                                 (immediate-children block children))))]
          (bean/->js (compact-normalized-refs
                      (sdk-utils/normalize-keyword-for-json block))))))))
