(ns frontend.db.restore
  "Fns for DB restore(from text or sqlite)"
  (:require [cljs-time.core :as t]
            [frontend.config :as config]
            [frontend.db.subs :as db-subs]
            [frontend.handler.worker :as worker-handler]
            [frontend.persist-db :as persist-db]
            [frontend.state :as state]
            [lambdaisland.glogi :as log]
            [promesa.core :as p]))

(defn restore-graph!
  "Restore db from SQLite"
  [repo & {:keys [import-type file-graph-import?] :as opts}]
  (state/set-state! :graph/loading? true)
  (->
   (p/let [start-time (t/now)
           opts (merge {:writable-session? (not (or config/publishing? import-type file-graph-import?))}
                       opts)
           {:keys [schema]} (persist-db/<open-and-fetch-schema repo opts)
           _ (when (nil? schema)
               (throw (ex-info "No valid schema found when reloading db" {:repo repo})))
           ;; Publishing graphs have no client-ops store; nothing can conflict
           conflicts-by-block (if config/publishing?
                                {}
                                (state/<invoke-db-worker
                                 :thread-api/db-sync-get-all-block-conflicts
                                 repo))
           _ (state/set-current-repo! repo)
           _ (db-subs/reset-graph! repo)
           _ (state/set-sync-block-conflicts! repo conflicts-by-block)
           _ (worker-handler/notify-pending-journal-created! repo)
           end-time (t/now)]
     (log/info ::restore-graph!
               (str "opens worker graph in "
                    (t/in-millis (t/interval start-time end-time)) " ms"))
     (state/pub-event! [:graph/restored repo])
     (state/pub-event! [:ui/re-render-root]))
   (p/finally #(state/set-state! :graph/loading? false))))
