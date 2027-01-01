(ns frontend.components.query.result
  "Query result related functionality for query components"
  (:require [clojure.string :as string]
            [frontend.db.hooks :as db-hooks]
            [logseq.shui.hooks :as hooks]))

(defn get-group-by-page
  [{:keys [result-transform query] :as query-config}
   {:keys [table? db-graph?]}]
  (if (or table? db-graph?)
    false
    (get query-config :group-by-page?
         (and (not result-transform)
              (not (and (string? query)
                        (string/includes? query "(by-page false)")))))))

(defn- uses-current-page?
  [kind query]
  (case kind
    :dsl
    (and (string? (:query query))
         (boolean (re-find #"(?i)<%\s*current\s+page\s*%>" (:query query))))

    :datalog
    (boolean (some #{:current-page ":current-page"} (:inputs query)))

    false))

(defn- query-spec
  [config query]
  (let [kind (if (:dsl-query? config) :dsl :datalog)
        current-block-uuid (or (:current-block-uuid config)
                               (:block/uuid (:block config))
                               (:block/uuid config))]
    (cond-> {:kind kind
             :query (:query query)}
      (and (= :dsl kind) (contains? config :cards?))
      (assoc :cards? (boolean (:cards? config)))

      (and (= :datalog kind) (contains? query :inputs))
      (assoc :inputs (vec (:inputs query)))

      (and (= :datalog kind) (contains? query :rules))
      (assoc :rules (vec (:rules query)))

      current-block-uuid
      (assoc :current-block-uuid current-block-uuid)

      (and (:current-page-title config)
           (uses-current-page? kind query))
      (assoc :current-page-title (:current-page-title config))

      (:today-day config)
      (assoc :today-day (:today-day config))

      (contains? query :remove-block-children?)
      (assoc :remove-block-children? (boolean (:remove-block-children? query)))

      (:result-transform query)
      (assoc :result-transform-edn (pr-str (:result-transform query))))))

(defn use-query-result
  "Subscribe to a renderer :query resource. Returns {:status ... :rows ...}.
   :loading/:missing keep rows nil so the query UI can show a spinner instead
   of the empty state. Query execution errors stay in the resource value and
   still throw into the query error boundary."
  [config query]
  (let [{:keys [status value error]}
        (db-hooks/use-resource-snapshot [:query (query-spec config query)])
        result (:rows value)
        query-error (:error value)
        query-result (:query-result config)]
    (hooks/use-effect! #(when (and query-result (= :ready status))
                          (reset! query-result result))
                       [query-result status result])
    (when (= :error status)
      (throw error))
    (when query-error
      (throw (ex-info (or (:message query-error) "Query failed")
                      (or (:data query-error) {}))))
    {:status status
     :rows result}))
