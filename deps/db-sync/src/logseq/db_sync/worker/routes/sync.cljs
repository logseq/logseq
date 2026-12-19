(ns logseq.db-sync.worker.routes.sync
  (:require [reitit.core :as r]))

(def ^:private route-data
  [["/health" {:methods {"GET" :sync/health}}]
   ["/pull" {:methods {"GET" :sync/pull}}]
   ["/checksum/diagnostics" {:methods {"GET" :sync/checksum-diagnostics}}]
   ["/snapshot/download" {:methods {"GET" :sync/snapshot-download}}]
   ["/snapshot/stream" {:methods {"GET" :sync/snapshot-stream}}]
   ["/admin/reset" {:methods {"DELETE" :sync/admin-reset}}]
   ["/tx/batch" {:methods {"POST" :sync/tx-batch}}]
   ["/tx/receipts" {:methods {"GET" :sync/tx-receipts}}]
   ["/snapshot/upload" {:methods {"POST" :sync/snapshot-upload}}]
   ;; DO-internal: the public dispatchers block `/internal/*` tails.
   ["/internal/close-sockets" {:methods {"POST" :sync/close-sockets}}]])

(def ^:private router
  (r/router route-data))

(defn match-route [method path]
  (when-let [match (r/match-by-path router path)]
    (when-let [handler (get-in match [:data :methods method])]
      (assoc match :handler handler))))
