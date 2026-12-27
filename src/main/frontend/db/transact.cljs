(ns frontend.db.transact
  "Provides async transact for use with ldb/transact!"
  (:require [clojure.core.async :as async]
            [clojure.core.async.interop :refer [p->c]]
            [frontend.common.async-util :include-macros true :refer [<?]]
            [frontend.state :as state]
            [frontend.util :as util]
            [lambdaisland.glogi :as log]
            [logseq.outliner.op :as outliner-op]
            [promesa.core :as p]))

(defn worker-call
  "Sends `request-f`'s request to the db worker. The promise it returns
  settles as the request does: should it fail, in any way, it rejects."
  [request-f]
  (let [response (p/deferred)]
    (async/go
      (try
        (let [result (<? (p->c (request-f)))]
          (if (:ex-data result)
            (do
              (log/error :worker-request-failed result)
              (p/reject! response result))
            (p/resolve! response result)))
        ;; the request rejected (`p->c` wraps its error) or threw: not left
        ;; pending, nor thrown out of this go block
        (catch :default e
          (let [error (if (= :promise-error (:error (ex-data e))) (ex-cause e) e)]
            (log/error :worker-request-failed error)
            (p/reject! response error)))))
    response))

(defn- ensure-local-op-tx-id
  [tx-meta]
  (cond-> (or tx-meta {})
    (nil? (:db-sync/tx-id tx-meta))
    (assoc :db-sync/tx-id (random-uuid))))

(defn transact [worker-transact repo tx-data tx-meta]
  (let [tx-meta' (-> tx-meta
                     ensure-local-op-tx-id
                     (assoc
                        ;; not from remote (rtc)
                      :local-tx? true))]
    (worker-call (fn async-request []
                   (p/do!
                    (state/<invoke-db-worker :thread-api/undo-redo-set-pending-editor-info
                                             repo
                                             (state/get-editor-info))
                    (worker-transact repo tx-data tx-meta'))))))

(defn apply-outliner-ops
  [conn ops opts]
  (when (seq ops)
    (if util/node-test?
      (outliner-op/apply-ops! conn ops opts)
      (let [opts' (-> opts
                      ensure-local-op-tx-id
                      (assoc
                       :client-id (:client-id @state/state)
                       :local-tx? true))
            request #(state/<invoke-db-worker
                      :thread-api/apply-outliner-ops
                      (state/get-current-repo)
                      ops
                      opts')]
        (frontend.db.transact/worker-call
         (fn []
           (p/do!
            (state/<invoke-db-worker :thread-api/undo-redo-set-pending-editor-info
                                     (state/get-current-repo)
                                     (state/get-editor-info))
            (request))))))))
