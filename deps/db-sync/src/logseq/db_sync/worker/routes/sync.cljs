(ns logseq.db-sync.worker.routes.sync
  (:require [reitit.core :as r]))

(def ^:private route-data
  [["/health" {:methods {"GET" :sync/health}}]
   ["/pull" {:methods {"GET" :sync/pull}}]
   ["/history/page" {:methods {"GET" :sync/page-history}}]
   ["/history/page-projection" {:methods {"GET" :sync/page-history-projection}}]
   ["/history/entity-projection" {:methods {"GET" :sync/entity-history-projection}}]
   ["/checksum/verify" {:methods {"POST" :sync/checksum-verify}}]
   ["/checksum/diagnostics" {:methods {"GET" :sync/checksum-diagnostics}}]
   ["/snapshot/download" {:methods {"GET" :sync/snapshot-download}}]
   ["/snapshot/stream" {:methods {"GET" :sync/snapshot-stream}}]
   ["/admin/reset" {:methods {"DELETE" :sync/admin-reset}}]
   ["/tx/batch" {:methods {"POST" :sync/tx-batch}}]
   ["/tx/receipts" {:methods {"GET" :sync/tx-receipts}}]
   ["/snapshot/upload" {:methods {"POST" :sync/snapshot-upload
                                  "GET" :sync/snapshot-upload-status}}]])

(def ^:private router
  (r/router route-data))

(defn match-route [method path]
  (when-let [match (r/match-by-path router path)]
    (when-let [handler (get-in match [:data :methods method])]
      (assoc match :handler handler))))
