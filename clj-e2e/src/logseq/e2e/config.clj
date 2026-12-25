(ns logseq.e2e.config)

(def ^:private default-port 3002)

(defn- resolve-port
  []
  (let [port (some-> (System/getProperty "port")
                     parse-long)]
    (if (pos-int? port) port default-port)))

(defonce *port (atom (resolve-port)))
(defonce *headless (atom true))
(defonce *slow-mo (atom 100))                  ; Set `slow-mo` lower to find more flaky tests
;; Safety net for an app load (navigation + app ready). Loads wait on the
;; app's ready signal, not on this; it only bounds a load that never gets there.
(defonce *app-ready-timeout-ms (atom 90000))
